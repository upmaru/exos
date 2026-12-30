defmodule ExOS.Executions.Events do
  @moduledoc """
  Replay and live delivery of committed transitions, from one exclusive journal cursor.

  `activity:{target}` carries the executions and approvals on a target that the caller
  may read, and `executions:{id}` the transitions of one execution. `ExOS.Journal.Visibility`
  decides for each event. A page scans a bounded sequence range even when all its rows are
  invisible. A target cursor below the latest cut is a gap, never a page.

  The entry that requests an approval also moves the execution of a governed write. On the
  feed of the target its submitter gets that as an `execution` event, and an approver or
  an operator the `approval` event. So nobody gets two events with one sequence.
  """
  import Ecto.Query

  alias ExOS.Capability.Approval
  alias ExOS.{Executions, Journal, Lifecycle, Repo, UUIDv7}
  alias ExOS.Executions.Execution
  alias ExOS.Journal.{Cut, Entry, Filter, Projection, Visibility}

  @window 64
  @kinds ~w(execution_recorded approval_requested execution_not_submitted capability_intent capability_accepted capability_denied capability_outcome capability_reconciled)
  @approvals ~w(approval_requested approval_decided approval_expired)

  @type event :: {name :: String.t(), payload :: map()}
  @type page :: %{events: [event()], after: non_neg_integer(), more: boolean(), rights: term()}

  @typedoc """
  The database could not be read, which says nothing about the caller's grants. It holds
  only the type of the error, because messages can quote statement parameters.
  """
  @type unavailable :: {:unavailable, error :: atom()}

  @doc "Whether the caller may read this topic now."
  @spec allowed(map(), String.t()) :: :ok | {:error, atom()} | unavailable()
  def allowed(a, topic), do: attempt(fn -> with({:ok, _} <- access(a, topic), do: :ok) end)

  defp attempt(read) do
    read.()
  rescue
    error -> {:unavailable, error.__struct__}
  catch
    :exit, _ -> {:unavailable, :exit}
  end

  @doc """
  What the caller may read of this topic now, and whether that includes `event`. Check it
  before each delivery. A page with other `rights` has to be read again. With the same
  rights, an approval may still have been decided, expired or withdrawn since.
  """
  @spec check(map(), String.t(), event()) ::
          {:ok, term(), boolean()} | {:error, atom()} | unavailable()
  def check(a, topic, event) do
    attempt(fn ->
      with {:ok, access} <- access(a, topic),
           do: {:ok, Visibility.rights(access), readable?(access, event)}
    end)
  end

  # An operator reads every approval, also one that a cut has removed since the page.
  defp readable?(%{operator: false} = access, {"approval", %{sequence: sequence}}) do
    case Repo.get(Entry, sequence) do
      nil -> false
      entry -> Visibility.entry?(access, entry)
    end
  end

  defp readable?(_, _), do: true

  defp access(a, "activity:" <> target) do
    if target == a.target, do: Executions.access(a), else: {:error, :execution_not_found}
  end

  defp access(a, "executions:" <> id) do
    with {:ok, access} <- Executions.history(a),
         {:ok, ^id} <- UUIDv7.cast(id),
         %Execution{} = execution <- Projection.checked(Execution, id),
         true <- Visibility.execution?(access, execution) do
      {:ok, access}
    else
      {:error, _} = error -> error
      _ -> {:error, :execution_not_found}
    end
  end

  defp access(_, _), do: {:error, :execution_not_found}

  @doc """
  Whether replay after `cursor` has every entry, or the last sequence a cut removed.
  Nothing here depends on whose entries were removed, so a gap says nothing about them.
  A cut never splits an execution, so the stream of one has all of its entries.
  """
  def continuous("activity:" <> _, cursor) do
    case Cut.current().sequence do
      cut when cursor < cut -> {:gap, cut}
      _ -> :ok
    end
  end

  def continuous("executions:" <> _, _), do: :ok

  @doc """
  The events after `cursor`. A filter is for the feed of a target, because all entries of one
  execution have the same namespace.
  """
  @spec page(map(), String.t(), non_neg_integer(), Filter.t() | nil) ::
          {:ok, page()} | {:gap, pos_integer()} | {:error, atom()} | unavailable()
  def page(a, topic, cursor, filter \\ nil) do
    attempt(fn ->
      read = fn -> snapshot(a, topic, cursor, filter) end
      {:ok, page} = Repo.transaction(read, mode: :deferred)
      page
    end)
  end

  defp snapshot(a, topic, cursor, filter) do
    with {:ok, access} <- access(a, topic),
         {:ok, filter} <- Filter.resolve(filter, a.target),
         :ok <- continuous(topic, cursor) do
      latest = Repo.aggregate(Entry, :max, :sequence) || 0
      from = max(cursor, Cut.current().sequence)
      last = Filter.through(filter, access, {from, latest}, @window)
      page = %{events: [], after: cursor, more: false, rights: Visibility.rights(access)}

      if last > cursor do
        events = events(access, topic, {from, last}, filter)
        {:ok, %{page | events: events, after: last, more: last < latest}}
      else
        {:ok, page}
      end
    end
  end

  defp events(access, "executions:" <> id, range, _) do
    access
    |> Visibility.executions()
    |> where([x], x.id == ^id)
    |> transitions(access, range, @kinds)
  end

  defp events(access, "activity:" <> _, range, filter) do
    kinds = if access.operator, do: @kinds -- @approvals, else: @kinds
    visible = access |> Visibility.executions() |> Filter.narrow(filter)
    events = transitions(visible, access, range, kinds) ++ approvals(access, range, filter)
    Enum.sort_by(events, fn {_, e} -> e.sequence end)
  end

  defp transitions(visible, access, {from, last}, kinds) do
    rows =
      from(x in visible,
        join: e in Entry,
        on: fragment("json_extract(?, '$.execution_id')", e.metadata) == x.id,
        where: e.sequence > ^from and e.sequence <= ^last and e.kind in ^kinds,
        where: e.gateway == x.gateway and e.principal == x.principal and e.target == x.target,
        order_by: e.sequence,
        select: {e, x.id}
      )
      |> Repo.all()

    for id <- rows |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
      true = Visibility.execution?(access, Projection.checked(Execution, id))
    end

    for {entry, id} <- rows do
      {"execution", Map.merge(stage(entry), %{sequence: entry.sequence, execution_id: id})}
    end
  end

  defp approvals(access, {from, last}, filter) do
    entries =
      from(e in Entry,
        where: e.sequence > ^from and e.sequence <= ^last and e.kind in @approvals,
        where: e.target == ^access.caller.target,
        order_by: e.sequence
      )
      |> Filter.narrow(filter)
      |> Repo.all()

    for entry <- entries, Visibility.entry?(access, entry) do
      # An operator has no other event for this transition of the execution.
      waiting? = access.operator and is_map_key(Journal.metadata(entry), "execution_id")
      {"approval", Map.merge(approval(entry), if(waiting?, do: stage(entry), else: %{}))}
    end
  end

  @doc """
  The public fields of an approval entry. The preview is the sealed content of the
  `pending` one and is read through the journal, under its content grant.
  """
  @spec approval(Entry.t()) :: map()
  def approval(entry) do
    true = Journal.valid?(entry)
    m = Journal.metadata(entry)
    approval = %{sequence: entry.sequence, approval_id: m["approval_id"]}

    case entry.kind do
      "approval_requested" ->
        approval
        |> Map.merge(waiting(m))
        |> Map.merge(%{
          status: "pending",
          operation_id: m["operation_id"],
          contract_version: m["contract_version"],
          plan_sha256: m["plan_sha256"],
          expires_at: m["expires_at"]
        })

      kind when kind in @approvals ->
        Map.put(approval, :status, Lifecycle.state_after(Approval, Approval.event(kind, m)))
    end
  end

  # The request of a trusted local call has no execution.
  defp waiting(%{"execution_id" => id, "step_id" => step}), do: %{execution_id: id, step_id: step}
  defp waiting(_), do: %{}

  defp stage(%Entry{kind: "execution_recorded"}), do: Execution.stage("recorded", nil)

  defp stage(%Entry{kind: kind} = entry) do
    m = Journal.metadata(entry)
    state = Lifecycle.state_after(Execution, Execution.event(kind, m))
    Execution.stage(state, Execution.reason(kind, m), m["native_operation_id"])
  end
end
