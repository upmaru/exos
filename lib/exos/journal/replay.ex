defmodule ExOS.Journal.Replay do
  @moduledoc """
  Recover the existing single-step execution and approval projections from
  genesis, or from the latest cut once its snapshot digest is verified. Never
  dispatch, authorize, consume an assertion or call a provider.
  The complete pass runs under the SQLite writer lock. A failure restores the
  previous projections. The writer deadline also bounds maintenance.
  """
  import Ecto.Query
  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.{Journal, Repo}
  alias ExOS.Journal.{Cut, Entry, Legacy, Projection, Writer}

  @maintenance [start_within: 5_000, timeout: 600_000]

  def verify, do: Writer.run(fn -> run(:verify) end, @maintenance)
  def rebuild, do: Writer.run(fn -> run(:rebuild) end, @maintenance)

  # Runs inside the migration that precedes cuts, so there is no table for them yet.
  @doc false
  def upgrade!(append) do
    {:ok, through} = verify_genesis()

    for {schema, kind, key} <- [
          {Execution, "execution_recorded", "dispatch_id"},
          {Approval, "approval_requested", "issued_at"}
        ] do
      each_source(kind, through, &bind(&1, schema, key, append))
    end

    {:ok, through} = verify_genesis()
    {:ok, _} = project(through, :legacy)
    :ok
  end

  defp verify_genesis do
    with {:ok, {through, _}} <-
           Journal.verified_tip({0, Cut.genesis().entry_hash}, &Cut.genesis/0),
         do: {:ok, through}
  end

  defp bind(entry, schema, key, append) do
    m = Journal.metadata(entry)

    unless Map.has_key?(m, key) or bound?(entry) do
      {binding, metadata} = binding(schema, m)

      attrs =
        entry
        |> Map.take([:gateway, :target, :principal])
        |> Map.merge(%{
          kind: binding,
          metadata: Map.put(metadata, "source_sequence", entry.sequence)
        })

      {:ok, _} = append.(attrs)
    end
  end

  defp bound?(entry) do
    Repo.exists?(
      from e in Entry,
        where: fragment("? IN ('receipt_bound', 'approval_bound')", e.kind),
        where: fragment("json_extract(?, '$.source_sequence')", e.metadata) == ^entry.sequence
    )
  end

  defp binding(Execution, m) do
    fields = Map.take(m, ~w(execution_id step_id request_sha256))
    {"receipt_bound", Map.put(fields, "dispatch_id", Legacy.dispatch_id(m["execution_id"]))}
  end

  defp binding(Approval, m) do
    fields = Map.take(m, ~w(approval_id plan_sha256))
    {"approval_bound", Map.put(fields, "issued_at", Legacy.issued_at(m["approval_id"]))}
  end

  defp run(mode) do
    with {:ok, through} <- Journal.verify_chain(),
         :ok <- Cut.verify(Cut.current()),
         do: project(through, mode)
  end

  defp project(through, mode) do
    reject_orphans!()
    restore(Execution, "execution_recorded", "execution_id", through, mode)
    restore(Approval, "approval_requested", "approval_id", through, mode)
    {:ok, through}
  end

  # An index lookup per source would otherwise miss a dangling transition
  # whose link names an execution or approval that never existed.
  defp reject_orphans! do
    for {key, source, kinds} <- [
          {"execution_id", "execution_recorded",
           ~w(receipt_bound execution_not_submitted capability_intent capability_outcome capability_denied)},
          {"approval_id", "approval_requested",
           ~w(approval_bound approval_decided approval_expired capability_intent)}
        ] do
      sql = """
      SELECT 1 FROM journal_entries AS e
      WHERE e.kind IN (#{Enum.map_join(kinds, ",", fn k -> "'#{k}'" end)})
      AND json_extract(e.metadata,'$.#{key}') IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM journal_entries AS s WHERE s.kind = ?
        AND json_extract(s.metadata,'$.#{key}') = json_extract(e.metadata,'$.#{key}')
        AND s.sequence < e.sequence) LIMIT 1
      """

      %{rows: []} = Repo.query!(sql, [source])
    end
  end

  defp restore(schema, kind, key, through, mode) do
    if mode == :rebuild, do: Repo.delete_all(schema)

    each_source(kind, through, fn entry ->
      id = Map.fetch!(Journal.metadata(entry), key)
      expected = Projection.load(schema, id)
      if mode == :rebuild, do: Repo.insert!(expected)

      if mode == :legacy,
        do: Legacy.verify!(expected),
        else: Projection.verify!(Repo.get!(schema, id), expected)
    end)

    count = Repo.aggregate(from(e in Entry, where: e.kind == ^kind), :count)
    ^count = Repo.aggregate(schema, :count)
    :ok
  end

  defp each_source(kind, through, fun, cursor \\ 0) do
    page =
      Repo.all(
        from e in Entry,
          where: e.kind == ^kind and e.sequence > ^cursor and e.sequence <= ^through,
          order_by: e.sequence,
          limit: 128
      )

    Enum.each(page, fun)
    if length(page) == 128, do: each_source(kind, through, fun, List.last(page).sequence)
  end
end
