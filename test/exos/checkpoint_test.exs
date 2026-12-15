defmodule ExOS.CheckpointTest do
  use ExOS.DataCase
  alias ExOS.Journal
  alias ExOS.Journal.{Checkpoint, Entry, Writer}
  alias Teals.MLDSA65

  setup do
    {public, key} = keypair()
    {:ok, first} = Checkpoint.issue(host_id(), key)

    {:ok, entry} =
      Journal.append(%{
        kind: "request",
        target: host_id(),
        principal: "agent",
        gateway: "g",
        metadata: %{"execution_id" => "execution", "step_id" => "step"}
      })

    {:ok, second} = Checkpoint.issue(host_id(), key)

    docs =
      Repo.all(from e in Entry, order_by: e.sequence)
      |> Enum.map(&Map.put(Journal.document(&1), "entry_hash", &1.entry_hash))

    {:ok, key: key, public: public, first: first, second: second, docs: docs, entry: entry}
  end

  test "only a continuous witnessed prefix can advance", %{
    public: public,
    first: first,
    second: second,
    docs: docs
  } do
    assert :ok = Checkpoint.advance(host_id(), public, nil, second, docs)
    assert :ok = Checkpoint.advance(host_id(), public, first, second, tl(docs))
    assert :ok = Checkpoint.advance(host_id(), public, second, second, [])
    assert {:error, :rollback} = Checkpoint.advance(host_id(), public, second, first, [])

    assert {:error, :invalid_checkpoint} =
             Checkpoint.advance("other", public, nil, first, [hd(docs)])

    {wrong, _} = keypair()
    assert {:error, :invalid_checkpoint} = Checkpoint.advance(host_id(), wrong, nil, second, docs)

    for incomplete <- [[], [List.last(docs)], Enum.reverse(tl(docs)), [Enum.at(docs, 1)]] do
      assert {:error, :incomplete_proof} =
               Checkpoint.advance(host_id(), public, first, second, incomplete)
    end

    assert [[stored]] = Repo.query!("SELECT document FROM journal_checkpoints").rows
    assert Jason.decode!(stored) == second
  end

  test "target, principal, gateway, execution and step links are independently bound", %{
    public: public,
    docs: [a, b, c],
    second: cp
  } do
    for path <- [
          ["target"],
          ["principal"],
          ["gateway"],
          ["metadata", "execution_id"],
          ["metadata", "step_id"]
        ] do
      replacement = put_in(b, path, "different")

      assert {:error, :invalid_proof} =
               Checkpoint.advance(host_id(), public, nil, cp, [a, replacement, c])
    end

    assert {:error, :invalid_checkpoint} =
             Checkpoint.advance(host_id(), public, nil, %{cp | "sequence" => 4}, [a, b, c])
  end

  test "a valid replacement suffix is detectable only after it was witnessed", %{
    public: pub,
    key: key,
    first: first,
    second: second,
    docs: [_, b, c]
  } do
    branch = rehash(%{b | "principal" => "other"})
    tip = rehash(%{c | "previous_hash" => branch["entry_hash"]})
    fields = Map.delete(second, "signature") |> Map.put("entry_hash", tip["entry_hash"])

    {:ok, sig} =
      MLDSA65.sign(
        key,
        "exos-journal-checkpoint/1" <> <<0>> <> ExOS.CanonicalJSON.encode!(fields)
      )

    replacement = Map.put(fields, "signature", Base.url_encode64(sig, padding: false))
    assert :ok = Checkpoint.advance(host_id(), pub, first, replacement, [branch, tip])

    assert {:error, :divergent_history} =
             Checkpoint.advance(host_id(), pub, second, replacement, [])
  end

  test "a checkpoint covers racing appends with bounded work inside the writer", %{
    second: cp,
    key: key
  } do
    {:ok, tip} = Journal.verified_tip({cp["sequence"], cp["entry_hash"]})
    for _ <- 1..64, do: Journal.append(%{kind: "journal"})
    assert {:ok, {67, _}} = Writer.run(fn -> {:ok, Journal.catch_up!(tip)} end)
    assert {:ok, _} = Journal.append(%{kind: "journal"})
    assert {:error, :journal_unavailable} = Writer.run(fn -> {:ok, Journal.catch_up!(tip)} end)
    assert {:ok, %{"sequence" => 69}} = Checkpoint.issue(host_id(), key, cp)
  end

  test "a corrupt suffix or a changed anchor never receives a new signature", %{
    key: key,
    second: cp
  } do
    {:ok, _} = Journal.append(%{kind: "journal"})
    Repo.query!("DROP TRIGGER journal_entries_no_update")

    for sequence <- [4, 3] do
      Repo.query!("UPDATE journal_entries SET target = 'other' WHERE sequence = ?", [sequence])
      assert {:error, {:broken_at, ^sequence}} = Checkpoint.issue(host_id(), key, cp)
      assert Repo.aggregate(Entry, :count) == 4
    end
  end

  test "failed signing cannot leave an issuance entry" do
    assert {:error, _} = Checkpoint.issue(host_id(), nil)
    assert {:ok, 3} = Journal.verify_chain()
  end

  defp rehash(doc),
    do: Map.put(doc, "entry_hash", Journal.document_hash(Map.delete(doc, "entry_hash")))
end
