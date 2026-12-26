defmodule ExOS.Executions.Events do
  @moduledoc """
  Own-history streams use the same exclusive journal cursor for replay and live
  delivery. Scan a bounded sequence range even when all its rows are invisible.
  A target cursor below the latest cut is a gap, never a page.
  Only committed receipt transitions can produce events.
  """
  import Ecto.Query

  alias ExOS.Executions
  alias ExOS.Executions.Execution
  alias ExOS.Journal.{Cut, Entry, Projection}
  alias ExOS.Repo

  @window 64
  @kinds ~w(execution_recorded execution_not_submitted capability_intent capability_denied capability_outcome)

  def allowed?(a, "activity:" <> target), do: target == a.target and Executions.readable?(a)

  def allowed?(a, "executions:" <> id) do
    Executions.readable?(a) and verified_owner?(a, id)
  rescue
    _ -> false
  end

  def allowed?(_, _), do: false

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

  def page(a, topic, cursor) do
    {:ok, page} = Repo.transaction(fn -> snapshot(a, topic, cursor) end, mode: :deferred)
    page
  rescue
    _ -> :error
  end

  defp snapshot(a, topic, cursor) do
    with true <- allowed?(a, topic),
         :ok <- continuous(topic, cursor) do
      latest = Repo.aggregate(Entry, :max, :sequence) || 0
      from = max(cursor, Cut.current().sequence)
      last = min(from + @window, latest)

      if last > cursor do
        {:ok, transitions(a, topic, from, last), last, last < latest}
      else
        {:ok, [], cursor, false}
      end
    else
      false -> :error
      gap -> gap
    end
  end

  defp verified_owner?(a, id) do
    case Projection.checked(Execution, id) do
      nil ->
        false

      record ->
        record.gateway == a.gateway and record.principal == a.principal and
          record.target == a.target
    end
  end

  defp owned(a, id) do
    query =
      from x in Execution,
        where: x.gateway == ^a.gateway and x.principal == ^a.principal and x.target == ^a.target

    if id, do: where(query, [x], x.id == ^id), else: query
  end

  defp transitions(a, topic, cursor, last) do
    id =
      case topic do
        "executions:" <> id -> id
        "activity:" <> _ -> nil
      end

    from(x in owned(a, id),
      join: e in Entry,
      on: fragment("json_extract(?, '$.execution_id')", e.metadata) == x.id,
      where: e.sequence > ^cursor and e.sequence <= ^last and e.kind in @kinds,
      where: e.gateway == x.gateway and e.principal == x.principal and e.target == x.target,
      order_by: e.sequence,
      select: {e.sequence, x.id, e.kind, fragment("json_extract(?, '$.code')", e.metadata)}
    )
    |> Repo.all()
    |> Enum.map(fn {sequence, id, kind, code} ->
      true = verified_owner?(a, id)
      %{sequence: sequence, execution_id: id, stage: stage(kind, code)}
    end)
  end

  defp stage("execution_recorded", _), do: "recorded"
  defp stage("execution_not_submitted", _), do: "not_submitted"
  defp stage("capability_intent", _), do: "running"
  defp stage("capability_denied", _), do: "denied"
  defp stage("capability_outcome", code), do: Execution.outcome_stage(code)
end
