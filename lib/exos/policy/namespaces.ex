defmodule ExOS.Policy.Namespaces do
  @moduledoc """
  Changes named by a policy activation, recorded by the same journal writer.

  The provisioner names the namespaces on each target. The owner's document
  names the principals there. These entries describe the two documents, not
  a decision about a particular request. Only the policy makes that decision.
  """

  alias ExOS.Journal
  alias ExOS.Journal.Namespace

  @limit 32

  # No activation entry for an unchanged revision or a central policy.
  def record(_, _, nil, _), do: :ok

  def record(previous, document, activation, check) do
    before = if previous, do: previous.grants, else: []
    after_grants = document.grants

    # A grant can name 256 targets and 256 namespaces. Work on one target
    # at a time instead of materializing all their combinations.
    (before ++ after_grants)
    |> Enum.flat_map(& &1.targets)
    |> Enum.uniq()
    |> Enum.sort()
    |> each(check, fn target ->
      with {:ok, old} <- index(before, target, document.kind, check),
           {:ok, new} <- index(after_grants, target, document.kind, check),
           do: entries(activation, target, old, new, check)
    end)
  end

  # Many grants can name the same pair. Check before merging each grant's
  # principals, even when the final comparison needs only one entry.
  defp index(grants, target, kind, check) do
    grants
    |> Stream.filter(&(target in &1.targets))
    |> Enum.reduce_while({:ok, %{}}, fn grant, {:ok, names} ->
      case check.() do
        :ok -> {:cont, {:ok, include_grant(names, grant, kind)}}
        error -> {:halt, error}
      end
    end)
  end

  defp include_grant(names, grant, kind) do
    value = value(grant, kind)

    Enum.reduce(grant.namespaces, names, fn name, acc ->
      Map.update(acc, name, value, &combine(&1, value))
    end)
  end

  defp value(%{operations: []}, :owner_grants), do: MapSet.new()
  defp value(grant, :owner_grants), do: MapSet.new(grant.principals)
  defp value(_, _), do: :open

  defp combine(:open, :open), do: :open
  defp combine(left, right), do: MapSet.union(left, right)

  defp entries(activation, target, old, new, check) do
    (Map.keys(old) ++ Map.keys(new))
    |> Enum.uniq()
    |> Enum.sort()
    |> each(check, fn name ->
      case change(old[name], new[name]) do
        nil -> :ok
        event -> append(activation, target, name, event)
      end
    end)
  end

  defp change(nil, :open), do: %{"event" => "namespace_opened"}
  defp change(:open, nil), do: %{"event" => "namespace_closed"}
  defp change(same, same), do: nil

  defp change(before, current) do
    old = before || MapSet.new()
    new = current || MapSet.new()

    unless MapSet.equal?(old, new) do
      {added, added_more} = difference(new, old)
      {removed, removed_more} = difference(old, new)

      %{
        "event" => "namespace_access",
        "added" => added,
        "added_more" => added_more,
        "removed" => removed,
        "removed_more" => removed_more
      }
    end
  end

  defp difference(left, right) do
    names = MapSet.difference(left, right)
    {names |> Enum.sort() |> Enum.take(@limit), max(MapSet.size(names) - @limit, 0)}
  end

  defp append(activation, target, name, event) do
    attrs = %{
      kind: "policy",
      principal: activation.principal,
      gateway: activation.gateway,
      target: target,
      metadata: Map.put(event, "activation_sequence", activation.sequence)
    }

    with {:ok, _} <-
           Journal.append_in_transaction(Namespace.put(attrs, name), activation.recorded_at),
         do: :ok
  end

  # A large comparison should release the writer even when most pairs
  # are unchanged and do not require an insert.
  defp each(items, check, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      with :ok <- check.(), :ok <- fun.(item) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end
end
