defmodule ExOS.Executions.Snapshot do
  @moduledoc """
  What a caller may read on a target as of one journal sequence, in bounded pages:
  pending approvals, then unresolved executions, then the most recent finished ones.

  Nothing is stored between pages. The journal only grows, so each page derives the state
  at the same sequence again, whatever was committed since. The continuation names that
  sequence and the position. It is encrypted under a key that ExOS creates at start and
  never stores, and it is bound to the caller, the target, the enrollment generation and
  what the caller could read. If any of these, or the retained journal, is no longer the
  same, the snapshot has expired and the caller starts again from the first page. It also
  holds the filter of the first page, which counts for all of them.
  """

  import Ecto.Query

  alias ExOS.Capability.Approval
  alias ExOS.{Executions, Repo}
  alias ExOS.Executions.{Events, Execution}
  alias ExOS.Journal.{Cut, Entry, Filter, Projection, Visibility}

  @page 32
  @recent 64
  @ttl_ms 300_000
  @before_all "00000000-0000-7000-8000-000000000000"
  @unresolved ~w(recorded awaiting_approval running indeterminate)

  @type t :: %{
          optional(:filtered) => true,
          sequence: non_neg_integer(),
          approvals: [map()],
          executions: [Execution.t()],
          next: String.t() | nil
        }

  @doc "Creates this boot's continuation key. Called once, before the endpoint starts."
  def create_key do
    :persistent_term.put({__MODULE__, :key}, :crypto.strong_rand_bytes(64))
  end

  @doc "The first page, limited by a filter if there is one, or the page that a continuation names."
  @spec page(map(), Filter.t() | nil | {:next, String.t()}) :: {:ok, t()} | {:error, atom()}
  def page(a, from) do
    {:ok, page} = Repo.transaction(fn -> read(a, from) end, mode: :deferred)
    page
  rescue
    _ -> {:error, :journal_unavailable}
  end

  defp read(a, from) do
    with {:ok, access} <- Executions.access(a),
         fresh = %{
           sequence: Repo.aggregate(Entry, :max, :sequence) || 0,
           cut: Cut.current().sequence,
           reader: reader(access),
           taken_at: now(),
           position: {:approvals, 0}
         },
         {:ok, state} <- start(fresh, a, from) do
      {approvals, executions, position} = fill(access, state, state.position, @page, {[], []})
      next = if position != :done, do: seal(%{state | position: position})

      page = %{
        sequence: state.sequence,
        approvals: approvals,
        executions: executions,
        next: next
      }

      {:ok, if(state.filter, do: Map.put(page, :filtered, true), else: page)}
    end
  end

  defp reader(%{caller: a} = access) do
    {a.gateway, a.principal, a.target, a.generation, Visibility.rights(access)}
  end

  defp start(%{cut: cut, reader: reader} = fresh, _, {:next, continuation}) do
    with {:ok, %{cut: ^cut, reader: ^reader} = state} <-
           Plug.Crypto.decrypt(key(), "snapshot", continuation),
         true <- fresh.taken_at - state.taken_at < ttl() do
      {:ok, state}
    else
      _ -> {:error, :snapshot_expired}
    end
  end

  defp start(fresh, a, filter) do
    with {:ok, filter} <- Filter.resolve(filter, a.target),
         do: {:ok, Map.put(fresh, :filter, filter)}
  end

  defp seal(state), do: Plug.Crypto.encrypt(key(), "snapshot", state)
  defp key, do: :persistent_term.get({__MODULE__, :key})
  defp ttl, do: Application.get_env(:exos, :snapshot_ttl_ms, @ttl_ms)

  # The key lives as long as this runtime, so its clock cannot be set back.
  defp now, do: System.monotonic_time(:millisecond)

  # `room` counts the rows read, visible or not, which bounds the work for a page.
  defp fill(_, _, position, room, {approvals, executions}) when room == 0 or position == :done,
    do: {approvals, executions, position}

  defp fill(access, state, {:approvals, last}, room, {approvals, executions}) do
    rows = pending(access, state.sequence, last, room)

    visible =
      for {entry, id} <- rows,
          Filter.keeps?(state.filter, entry),
          Visibility.entry?(access, entry) do
        %Approval{} = Projection.checked(Approval, id)
        Events.approval(entry)
      end

    position =
      if length(rows) < room,
        do: {:unresolved, @before_all},
        else: {:approvals, rows |> List.last() |> elem(0) |> Map.fetch!(:sequence)}

    fill(access, state, position, room - length(rows), {approvals ++ visible, executions})
  end

  defp fill(access, state, {:unresolved, last}, room, {approvals, executions}) do
    rows = unresolved(access, state, last, room)

    position =
      if length(rows) < room, do: {:finished, nil, @recent}, else: {:unresolved, List.last(rows)}

    found = Enum.map(rows, &as_of(access, &1, state.sequence))
    fill(access, state, position, room - length(rows), {approvals, executions ++ found})
  end

  defp fill(access, state, {:finished, before, left}, room, {approvals, executions}) do
    limit = min(room, left)
    rows = finished(access, state, before || state.sequence + 1, limit)

    position =
      if length(rows) < limit or left == limit,
        do: :done,
        else: {:finished, rows |> List.last() |> elem(1), left - limit}

    found = Enum.map(rows, fn {id, _} -> as_of(access, id, state.sequence) end)
    fill(access, state, position, room - length(rows), {approvals, executions ++ found})
  end

  # A submitter learns nothing from pages that only skip the requests of others.
  defp pending(%{operator: false, approver: false}, _, _, _), do: []

  defp pending(access, sequence, last, limit) do
    Repo.all(
      from p in Approval,
        join: e in Entry,
        on: e.sequence == p.request_sequence,
        where: e.target == ^access.caller.target,
        where: e.sequence > ^last and e.sequence <= ^sequence,
        where: p.expires_at > ^System.os_time(:millisecond),
        where: is_nil(p.decision_sequence) or p.decision_sequence > ^sequence,
        where: is_nil(p.expiry_sequence) or p.expiry_sequence > ^sequence,
        order_by: e.sequence,
        limit: ^limit,
        select: {e, p.id}
    )
  end

  # An execution that moved on since was unresolved then, if it already existed.
  defp unresolved(access, %{sequence: sequence, filter: filter}, last, limit) do
    Repo.all(
      from x in Filter.narrow(Visibility.executions(access), filter),
        join: e in Entry,
        on: fragment("json_extract(?, '$.execution_id')", e.metadata) == x.id,
        where: e.kind == "execution_recorded" and e.sequence <= ^sequence,
        where: x.current_state in @unresolved or x.journal_sequence > ^sequence,
        where: x.id > ^last,
        order_by: x.id,
        limit: ^limit,
        select: x.id
    )
  end

  defp finished(access, %{filter: filter}, before, limit) do
    Repo.all(
      from x in Filter.narrow(Visibility.executions(access), filter),
        where: x.current_state not in @unresolved and x.journal_sequence < ^before,
        order_by: [desc: x.journal_sequence],
        limit: ^limit,
        select: {x.id, x.journal_sequence}
    )
  end

  defp as_of(access, id, sequence) do
    true = Visibility.execution?(access, Projection.checked(Execution, id))
    %Execution{} = Projection.load(Execution, id, sequence)
  end
end
