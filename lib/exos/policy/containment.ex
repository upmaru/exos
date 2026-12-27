defmodule ExOS.Policy.Containment do
  @moduledoc """
  Finds what owner grants allow beyond the baseline.

  Evaluation takes the intersection anyway. This check lets ExOS refuse a document
  that contains a grant which could never take effect, and name it. Each entry has
  to fit inside a single baseline entry, because entries never combine. Only a grant can
  name principals that the baseline does not list, under its `new_principals`.
  """

  alias ExOS.Policy.{Document, Grant}

  @type excess :: %{entry: String.t(), fields: [atom()]}

  @spec excess(Document.t(), Document.t()) :: [excess()]
  def excess(%Document{kind: :owner_grants} = owner, %Document{kind: :baseline} = baseline) do
    grants =
      for grant <- owner.grants,
          fields = nearest(baseline.grants, &grant_excess(grant, &1)),
          fields != [],
          do: %{entry: "grants/" <> grant.id, fields: fields}

    grants ++
      entries("approvers", owner.approvers, baseline.approvers) ++
      entries("operator_readers", owner.operator_readers, baseline.operator_readers)
  end

  defp entries(name, owner, baseline) do
    for {entry, index} <- Enum.with_index(owner),
        fields = nearest(baseline, &unlisted(entry, &1, Map.keys(entry))),
        fields != [],
        do: %{entry: "#{name}/#{index}", fields: Enum.sort(fields)}
  end

  defp nearest([], _), do: [:operations]
  defp nearest(baseline, excess), do: baseline |> Enum.map(excess) |> Enum.min_by(&length/1)

  defp grant_excess(grant, bound) do
    named = Enum.reject(grant.principals, &Grant.new_principal?(bound, &1))

    unlisted(%{grant | principals: named}, bound, Grant.lists()) ++
      if(limits?(grant.limits, bound.limits), do: [], else: [:limits]) ++
      if(bound.approval == :always and grant.approval != :always, do: [:approval], else: [])
  end

  # A request states exactly the limits that both sides name, so the names must match.
  defp limits?(limits, caps) do
    Map.keys(limits) == Map.keys(caps) and
      Enum.all?(limits, fn {name, limit} -> limit <= caps[name] end)
  end

  defp unlisted(entry, bound, fields),
    do: Enum.reject(fields, &(Map.fetch!(entry, &1) -- Map.fetch!(bound, &1) == []))
end
