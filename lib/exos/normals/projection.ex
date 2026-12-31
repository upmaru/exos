defmodule ExOS.Normals.Projection do
  @moduledoc """
  Rebuilds the revisions of approved normals from their ordered `normal` entries. Writes,
  reads and recovery use the same checks.

  What a cut removed is there as its marker (`ExOS.Journal.Marker`), which has the entry.
  So the history of a key starts at its latest marker, or at its first entry.
  """
  import Ecto.Query

  alias ExOS.{CanonicalJSON, Journal, Lifecycle, Repo, UUIDv7}
  alias ExOS.Journal.{Entry, Marker}
  alias ExOS.Normals.{Document, Normal}

  @ended ~w(event gateway operation principal revision)

  @typedoc "The last revision that a key ever had, or 0, and its rows with the newest first."
  @type history :: %{revision: non_neg_integer(), normals: [Normal.t()]}

  @empty %{revision: 0, normals: []}

  @doc "The history of one key, if its rows are what the journal says. Otherwise it raises."
  @spec checked(Document.key()) :: history()
  def checked(key) do
    # One snapshot of the rows and the entries. Inside a write it is that of the write.
    {:ok, history} =
      Repo.transaction(
        fn ->
          history = key |> entries() |> Enum.reduce(resume(marker(key)), &follow(&2, &1))
          rows = from n in Normal, where: ^Enum.to_list(row(key)), order_by: [desc: n.revision]
          stored = Repo.all(rows)
          verify!(stored, history.normals)
          %{history | normals: stored}
        end,
        mode: :deferred
      )

    history
  end

  @doc "What this entry makes of the history. It raises if the entry does not fit."
  @spec follow(history(), Entry.t()) :: history()
  def follow(history, %Entry{kind: "normal"} = entry) do
    ensure!(Journal.valid?(entry))
    metadata = Journal.metadata(entry)
    normals = history.normals |> end_active(entry, Normal.event("normal", metadata))
    follow(%{history | normals: normals}, entry, metadata)
  end

  defp follow(history, entry, %{"event" => "set"} = metadata) do
    {:ok, document} = Document.from_entry(entry)
    ensure!(document["revision"] == history.revision + 1)
    normal = normal(document, entry, metadata)
    %{revision: normal.revision, normals: [normal | history.normals]}
  end

  defp follow(%{normals: [ended | _]} = history, entry, %{"event" => "withdrawn"} = metadata) do
    ensure!(ended.ended_sequence == entry.sequence)
    ensure!(metadata["revision"] == ended.revision and withdrawal?(metadata))
    ensure!(entry.principal == "system:exos" or person?(entry, ended.principal))
    history
  end

  # Only an owner sets a normal: never ExOS itself, and never the agent that gets it. Whether
  # they are one is checked before the entry is written.
  defp person?(entry, agent) do
    is_binary(entry.gateway) and is_binary(entry.principal) and
      entry.principal not in ["system:exos", agent]
  end

  defp normal(document, entry, metadata) do
    ensure!(person?(entry, document["principal"]))
    {:ok, id} = UUIDv7.cast(metadata["normal_id"])

    fields = %{
      id: id,
      revision: document["revision"],
      instance: document["instance"],
      namespace_total: document["namespace_total"],
      digest: Document.digest(document),
      owner_gateway: entry.gateway,
      owner_principal: entry.principal,
      set_sequence: entry.sequence
    }

    struct!(Normal, Map.merge(row(document), fields))
  end

  defp end_active([%{current_state: "active"} = active | ended], entry, name) do
    to = Lifecycle.next_state(active, name)
    version = active.lock_version + 1
    [%{active | current_state: to, lock_version: version, ended_sequence: entry.sequence} | ended]
  end

  defp end_active(normals, _, _), do: normals

  defp withdrawal?(metadata), do: Enum.sort(Map.keys(metadata)) == @ended

  # Where a history goes on after a cut.
  defp resume(nil), do: @empty

  defp resume(%Marker{document: document}) do
    entry = entry(Jason.decode!(document))

    case Journal.metadata(entry) do
      %{"event" => "set", "revision" => revision} ->
        follow(%{@empty | revision: revision - 1}, entry)

      %{"event" => "withdrawn", "revision" => revision} = metadata ->
        ensure!(withdrawal?(metadata))
        %{@empty | revision: revision}
    end
  end

  defp entry(document) do
    fields = for name <- Entry.__schema__(:fields), do: {name, document[Atom.to_string(name)]}
    entry = struct!(Entry, fields)
    metadata = CanonicalJSON.encode!(document["metadata"])
    %{entry | metadata: metadata, entry_hash: Journal.document_hash(document)}
  end

  defp marker(key) do
    key = CanonicalJSON.encode!(key)

    Repo.one(
      from m in Marker,
        where: m.kind == "normal" and m.key == ^key,
        order_by: [desc: m.sequence],
        limit: 1
    )
  end

  defp entries(key) do
    Repo.all(
      from e in Entry,
        where: e.kind == "normal" and e.target == ^key["target"],
        where: e.namespace == ^key["namespace"],
        where: fragment("json_extract(?, '$.gateway')", e.metadata) == ^key["gateway"],
        where: fragment("json_extract(?, '$.principal')", e.metadata) == ^key["principal"],
        where: fragment("json_extract(?, '$.operation')", e.metadata) == ^key["operation"],
        order_by: e.sequence
    )
  end

  @doc """
  Compares every row with the journal, or makes all of them new. Only as part of
  `ExOS.Journal.Replay`, which verified the chain and the markers before.
  """
  @spec restore(:verify | :rebuild) :: :ok
  def restore(mode) do
    histories(:all, fn -> :ok end)
    |> Enum.flat_map(fn {_, history} -> history.normals end)
    |> store(mode)
  end

  @doc """
  Active revisions in the writer's transaction. Derive the set from the journal first.
  An absent row must never let a normal survive a withdrawal and return on replay.
  """
  @spec checked_active((-> :ok)) :: [Normal.t()]
  def checked_active(check!) do
    active =
      for {_, %{normals: [%Normal{current_state: "active"} = normal]}} <-
            histories(:latest, check!),
          into: %{},
          do: {normal.set_sequence, normal}

    {checked, missing} =
      from(n in Normal, where: n.current_state == "active", order_by: n.set_sequence)
      |> Repo.stream(max_rows: 64)
      |> Enum.map_reduce(active, fn row, remaining ->
        check!.()
        {expected, rest} = Map.pop!(remaining, row.set_sequence)
        verify!([row], [expected])
        {row, rest}
      end)

    ensure!(map_size(missing) == 0)
    checked
  end

  defp histories(mode, check!) do
    # Later markers replace earlier ones for the same key.
    start =
      from(m in Marker, where: m.kind == "normal", order_by: m.sequence)
      |> Repo.stream(max_rows: 64)
      |> Enum.reduce(%{}, fn marker, acc ->
        check!.()
        Map.put(acc, marker.key, resume(marker))
      end)

    from(e in Entry, where: e.kind == "normal", order_by: e.sequence)
    |> Repo.stream(max_rows: 64)
    |> Enum.reduce(start, fn entry, histories ->
      check!.()
      key = Marker.normal(Journal.document(entry))
      history = histories |> Map.get(key, @empty) |> follow(entry)
      Map.put(histories, key, keep(history, mode))
    end)
  end

  # Activation needs only the revision number and any active row to follow the next entry.
  defp keep(history, :all), do: history

  defp keep(%{normals: [%{current_state: "active"} = active | _]} = history, :latest),
    do: %{history | normals: [active]}

  defp keep(history, :latest), do: %{history | normals: []}

  defp store(normals, mode) do
    if mode == :rebuild do
      Repo.delete_all(Normal)
      Enum.each(normals, &Repo.insert!/1)
    end

    verify!(Repo.all(from n in Normal, order_by: n.set_sequence), by_sequence(normals))
  end

  defp by_sequence(normals), do: Enum.sort_by(normals, & &1.set_sequence)

  @doc "Raises unless the stored rows are exactly the derived ones."
  @spec verify!([Normal.t()], [Normal.t()]) :: :ok
  def verify!(stored, derived),
    do: ensure!(Enum.map(stored, &fields/1) == Enum.map(derived, &fields/1))

  defp fields(normal), do: Map.take(normal, Normal.__schema__(:fields))

  defp row(key),
    do:
      Map.new(~w(gateway principal target namespace operation)a, &{&1, Map.fetch!(key, "#{&1}")})

  defp ensure!(true), do: :ok
  defp ensure!(_), do: raise("normal projection mismatch")
end
