defmodule ExOS.Journal.ContentTest do
  use ExOS.DataCase

  alias ExOS.Capability.Runtime
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal
  alias ExOS.Journal.{Content, Entry, Writer}
  alias ExOS.SealReader

  @secret "TOKEN=correct horse battery staple"

  setup do
    {reader, private} = SealReader.keypair()
    provision(reader)
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    {:ok, reader: reader, private: private}
  end

  test "an entry chains sealed content that only the reader opens", %{
    reader: reader,
    private: private
  } do
    assert {:ok, entry} = append(@secret)
    stored = Repo.get_by!(Content, journal_sequence: entry.sequence)

    assert %{"execution_id" => "e1", "content" => reference} = Journal.metadata(entry)
    assert reference == %{"id" => stored.id, "length" => 34, "key_id" => key_id(reader)}
    assert entry.content_sha256 == sha256(stored.sealed)
    refute entry.content_sha256 == sha256(@secret)

    context = Content.context(host_id(), stored.id)
    assert SealReader.open(private, context, stored.sealed) == @secret
    assert {:ok, 2} = Journal.verify_chain()
  end

  test "the hash chain covers the content digest and reference" do
    {:ok, entry} = append(@secret)
    assert Journal.valid?(entry)
    refute Journal.valid?(%{entry | content_sha256: sha256("other")})

    metadata = put_in(Journal.metadata(entry), ["content", "id"], ExOS.UUIDv7.generate())
    refute Journal.valid?(%{entry | metadata: ExOS.CanonicalJSON.encode!(metadata)})
  end

  @tag :tmp_dir
  test "a copied database discloses no content", %{tmp_dir: dir} do
    {:ok, content} = Content.seal(@secret)
    refute inspect(content, limit: :infinity, printable_limit: :infinity) =~ "correct horse"
    {:ok, _} = Journal.append(%{attrs() | metadata: %{}} |> Map.put(:content, content))

    # Write every table as an operator's dump would, then search the raw text.
    tables =
      Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows |> List.flatten()

    dump = Enum.map(tables, &Repo.query!("SELECT * FROM \"#{&1}\"").rows)
    path = Path.join(dir, "dump")
    File.write!(path, :erlang.term_to_binary(dump))
    copy = File.read!(path)

    assert copy =~ content.sealed
    for hidden <- [@secret, Base.encode64(@secret), sha256(@secret)], do: refute(copy =~ hidden)
  end

  test "without a reader key nothing is sealed or journaled" do
    provision(nil)
    assert Content.seal(@secret) == {:error, :reader_key_unavailable}

    :ok = Keys.put({:error, :no_seed})
    assert Content.seal(@secret) == {:error, :reader_key_unavailable}
    assert Repo.aggregate(Entry, :count) == 0

    # Entries without content still need no reader.
    assert {:ok, %Entry{content_sha256: nil}} = Journal.append(attrs())
  end

  test "rotation is journaled once and earlier content keeps its key", %{
    reader: first,
    private: old_private
  } do
    {:ok, old} = append("old")
    {:ok, _} = append("old again")

    {second, new_private} = SealReader.keypair()
    provision(second)
    {:ok, new} = append("new")

    assert [
             %{"event" => "reader_key", "key_id" => a},
             %{"event" => "reader_key", "key_id" => b, "previous_key_id" => a}
           ] = policies()

    assert {a, b} == {key_id(first), key_id(second)}
    assert open(old, old_private) == "old"
    assert open(old, new_private) == :error
    assert open(new, new_private) == "new"
    assert open(new, old_private) == :error
  end

  test "content sealed before a rotation is refused, then resealed", %{reader: first} do
    {:ok, stale} = Content.seal(@secret)
    provision(SealReader.keypair() |> elem(0))
    assert Journal.append(Map.put(attrs(), :content, stale)) == {:error, :reader_key_changed}

    provision(nil)
    assert Journal.append(Map.put(attrs(), :content, stale)) == {:error, :reader_key_changed}
    assert Repo.aggregate(Entry, :count) == 0
    assert Repo.aggregate(Content, :count) == 0

    provision(first)
    assert {:ok, _} = Journal.append(Map.put(attrs(), :content, stale))
  end

  test "startup journals a changed or withdrawn key, and an unreadable seed changes nothing", %{
    reader: reader
  } do
    assert :ok = Journal.sync_reader_key()
    assert :ok = Journal.sync_reader_key()
    assert [%{"key_id" => id}] = policies()
    assert id == key_id(reader)

    :ok = Keys.put({:error, :unreadable})
    assert :ok = Journal.sync_reader_key()
    assert [_] = policies()

    provision(nil)
    assert :ok = Journal.sync_reader_key()
    assert [_, %{"event" => "reader_key", "previous_key_id" => ^id} = withdrawn] = policies()
    refute Map.has_key?(withdrawn, "key_id")

    provision(reader)
    restart_runtime()
    assert [_, _, %{"key_id" => ^id}] = policies()
  end

  test "a caller's failed transaction leaves neither the entry nor its content" do
    {:ok, content} = Content.seal(@secret)

    assert {:error, :refused} =
             Writer.run(fn ->
               {:ok, _} =
                 Journal.append_in_transaction(Map.put(attrs(), :content, content), now())

               {:error, :refused}
             end)

    assert Repo.aggregate(Entry, :count) == 0
    assert Repo.aggregate(Content, :count) == 0
  end

  test "stored content cannot be changed, removed, replaced or attached to another entry" do
    {:ok, entry} = append(@secret)
    {:ok, plain} = Journal.append(attrs())
    %{id: id} = Repo.get_by!(Content, journal_sequence: entry.sequence)
    insert = "INTO journal_contents (id, journal_sequence, sealed) VALUES (?, ?, 'x')"

    for {sql, params} <- [
          {"UPDATE journal_contents SET sealed = 'x'", []},
          {"DELETE FROM journal_contents", []},
          {"INSERT OR REPLACE " <> insert, [id, entry.sequence]},
          {"INSERT " <> insert, [ExOS.UUIDv7.generate(), plain.sequence]}
        ] do
      assert {:error, %{message: message}} = Repo.query(sql, params)
      assert message =~ "journal content"
    end
  end

  test "a seed with an unusable reader key is refused whole", %{reader: reader} do
    {public, _} = keypair()
    gateways = [{"macus", [{"k1", public, %{}}]}]
    valid = SealReader.document(reader)
    x25519 = SealReader.document(binary_part(reader, 1184, 32))

    assert {:ok, %Seed{reader: %{public_key: ^reader}}} =
             Seed.parse(seed_document(gateways, %{"reader" => valid}))

    assert {:ok, %Seed{reader: nil}} = Seed.parse(seed_document(gateways))

    for invalid <- [
          x25519,
          %{valid | "alg" => "X25519"},
          Map.delete(valid, "alg"),
          Map.update!(valid, "public_key", &(&1 <> "=")),
          SealReader.document(:binary.copy(<<255>>, 1216)),
          nil
        ] do
      assert Seed.parse(seed_document(gateways, %{"reader" => invalid})) == {:error, :invalid}
    end
  end

  defp provision(reader) do
    {public, _} = keypair()
    overrides = if reader, do: %{"reader" => SealReader.document(reader)}, else: %{}
    {:ok, seed} = Seed.parse(seed_document([{"macus", [{"k1", public, %{}}]}], overrides))
    :ok = Keys.put(seed)
  end

  defp restart_runtime do
    :ok = Supervisor.terminate_child(ExOS.Supervisor, Runtime)
    {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Runtime)
  end

  defp attrs, do: %{kind: "result", target: host_id(), metadata: %{"execution_id" => "e1"}}

  defp append(text) do
    {:ok, content} = Content.seal(text)
    Journal.append(Map.put(attrs(), :content, content))
  end

  defp open(entry, private) do
    %{id: id, sealed: sealed} = Repo.get_by!(Content, journal_sequence: entry.sequence)
    SealReader.open(private, Content.context(host_id(), id), sealed)
  end

  defp policies do
    from(e in Entry, where: e.kind == "policy", order_by: e.sequence)
    |> Repo.all()
    |> Enum.map(&Journal.metadata/1)
  end

  defp key_id(public), do: sha256(public)
  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
