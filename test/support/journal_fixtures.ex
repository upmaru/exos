defmodule ExOS.JournalFixtures do
  @moduledoc "The gateway's side of checkpoints and cuts, and journal rows without a caller."

  import Ecto.Query

  alias ExOS.{CanonicalJSON, Journal, Repo}
  alias ExOS.Journal.{AssertionUse, Checkpoint, Cut, Entry}
  alias Teals.MLDSA65

  @doc "All entry documents after `cursor`, as a complete chain view returns them."
  def documents(cursor \\ 0) do
    from(e in Entry, where: e.sequence > ^cursor, order_by: e.sequence)
    |> Repo.all()
    |> Enum.map(&Map.put(Journal.document(&1), "entry_hash", &1.entry_hash))
  end

  @doc "Signs `fields` as the holder of `key` would, whatever they say."
  def sign(fields, key, domain) do
    {:ok, sig} = MLDSA65.sign(key, domain <> <<0>> <> CanonicalJSON.encode!(fields))
    Map.put(fields, "signature", Base.url_encode64(sig, padding: false))
  end

  @doc "The acknowledgement gateway `macus` signs with its key `k1`."
  def acknowledge(manifest, key, overrides \\ %{}) do
    manifest
    |> Map.delete("signature")
    |> Map.merge(%{"gateway" => "macus", "key_id" => "k1"})
    |> Map.merge(overrides)
    |> sign(key, "exos-journal-retention-ack/1")
  end

  @doc "Runs a whole cut: propose, verify as the gateway, acknowledge and prune."
  def cut!(host, {public, key}, gateway_key, through, previous \\ nil) do
    {:ok, saved} = Checkpoint.issue(host, key)
    {:ok, manifest} = Cut.propose(host, key, through)
    from = if previous, do: previous["sequence"], else: 0
    entries = Enum.take_while(documents(from), &(&1["sequence"] <= saved["sequence"]))
    :ok = Checkpoint.verify_cut(host, public, saved, previous, manifest, entries)
    {:ok, entry} = Cut.prune(host, public, manifest, acknowledge(manifest, gateway_key))
    %{manifest: manifest, saved: saved, entry: entry}
  end

  @doc "Ends the replay window of every admitted request, as time would."
  def expire_claims, do: Repo.update_all(AssertionUse, set: [expires_at: 0])

  @doc "Deletes sealed bytes as storage loss or retention would."
  def drop_contents do
    %{rows: [[ddl]]} =
      Repo.query!("SELECT sql FROM sqlite_master WHERE name = 'journal_contents_no_delete'")

    Repo.query!("DROP TRIGGER journal_contents_no_delete")
    Repo.query!("DELETE FROM journal_contents")
    Repo.query!(ddl)
  end
end
