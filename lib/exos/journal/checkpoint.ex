defmodule ExOS.Journal.Checkpoint do
  @moduledoc """
  ML-DSA-65 witnesses for exos-journal/1. A signature authenticates a tip.
  A caller advances its independently retained tip only after validating
  every link through the new one. A filtered page is insufficient evidence.
  """
  alias ExOS.{CanonicalJSON, Journal, Repo, UUIDv7}
  alias ExOS.Journal.{Marker, Writer}
  alias Teals.MLDSA65

  @checkpoint "exos-journal-checkpoint/1" <> <<0>>
  @manifest "exos-journal-retention/1" <> <<0>>
  @acknowledgement "exos-journal-retention-ack/1" <> <<0>>
  @genesis String.duplicate("0", 64)

  # Verify only the new suffix on a deferred read connection. The signer
  # keeps its own last committed proof in memory and restarts from genesis.
  def issue(host, key, previous \\ nil) do
    with {:ok, public} <- MLDSA65.public_key(key),
         {:ok, n, hash} <- anchor(host, public, previous),
         {:ok, tip} <- Journal.verified_tip({n, hash}) do
      commit(host, key, tip)
    end
  rescue
    _ -> {:error, :journal_unavailable}
  end

  defp commit(host, key, tip) do
    Writer.run(fn ->
      Journal.catch_up!(tip)

      attrs = %{
        kind: "journal",
        target: host,
        principal: "system:exos",
        metadata: %{"event" => "checkpoint"}
      }

      with {:ok, e} <- Journal.append_in_transaction(attrs, System.system_time(:millisecond)) do
        sign_and_store(host, key, e)
      end
    end)
  end

  # Persist the latest local signature with its journal entry. This cache
  # cannot stand in for a gateway's independently witnessed checkpoint.
  defp sign_and_store(host, key, e) do
    fields = %{"host" => host, "sequence" => e.sequence, "entry_hash" => e.entry_hash}

    with {:ok, proof} <- sign(key, @checkpoint, fields) do
      row = %{id: UUIDv7.generate(), host: host, document: CanonicalJSON.encode!(proof)}

      {1, _} =
        Repo.insert_all("journal_checkpoints", [row],
          on_conflict: {:replace, [:document]},
          conflict_target: [:host]
        )

      {:ok, proof}
    end
  end

  @doc false
  def sign_manifest(host, key, %{sequence: n, entry_hash: hash, digest: digest}) do
    fields = %{"host" => host, "sequence" => n, "entry_hash" => hash, "snapshot_sha256" => digest}
    sign(key, @manifest, fields)
  end

  defp sign(key, domain, fields) do
    with {:ok, sig} <- MLDSA65.sign(key, message(domain, fields)),
         do: {:ok, Map.put(fields, "signature", Base.url_encode64(sig, padding: false))}
  end

  @doc """
  Verify decoded checkpoint and entry documents against a pinned host and
  public key. Supply nil only when verifying from genesis. On any error keep
  the saved checkpoint and report the failure.

  To verify a retained journal from its first entry, `previous` may be the manifest
  of a cut that this reader itself accepted with `verify_cut/6`. Never pass one that
  only the host vouches for. A reader whose checkpoint is older than the cut, and that
  has no such manifest, gets `:incomplete_proof` and must report unverifiable history.

  `entries` is a list, or a page of `GET /journal`. One that is `filtered` proves nothing and
  gets `:incomplete_proof`, whatever is in it.
  """
  def advance(host, public, previous, candidate, %{} = page),
    do:
      with({:ok, entries} <- whole(page), do: advance(host, public, previous, candidate, entries))

  def advance(host, public, previous, candidate, entries) do
    with {:ok, from, hash} <- anchor(host, public, previous),
         {:ok, to, expected} <- verify(host, public, candidate) do
      cond do
        to < from -> {:error, :rollback}
        to == from and expected != hash -> {:error, :divergent_history}
        true -> continuity(entries, from, hash, to, expected)
      end
    end
  rescue
    _ -> {:error, :invalid_proof}
  end

  @doc """
  The check a gateway makes before it acknowledges a retention manifest.

  `saved` is its own checkpoint, which must be at or after the cut. `previous` is the
  last manifest it accepted, or nil if nothing was removed yet. `entries` are all
  documents after that cut through `saved`. The gateway keeps the manifest durably
  before it signs, because it is the only bridge across the removed entries. `entries` can be
  a page, as for `advance/5`.
  """
  def verify_cut(host, public, saved, previous, manifest, %{} = page) do
    with {:ok, entries} <- whole(page),
         do: verify_cut(host, public, saved, previous, manifest, entries)
  end

  def verify_cut(host, public, saved, previous, manifest, entries) do
    with {:ok, from, hash, digest} <- cut(host, public, previous),
         {:ok, cut, cut_hash, cut_digest} <- verify_manifest(host, public, manifest),
         {:ok, to, expected} <- verify(host, public, saved),
         :ok <- if(cut > to, do: {:error, :unwitnessed_cut}, else: :ok),
         :ok <- if(cut <= from, do: {:error, :rollback}, else: :ok),
         :ok <- continuity(entries, from, hash, to, expected) do
      removed = Enum.take(entries, cut - from)

      cond do
        List.last(removed)["entry_hash"] != cut_hash -> {:error, :divergent_history}
        snapshot(removed, digest) != cut_digest -> {:error, :snapshot_mismatch}
        true -> :ok
      end
    end
  rescue
    _ -> {:error, :invalid_proof}
  end

  defp whole(%{"filtered" => _}), do: {:error, :incomplete_proof}
  defp whole(%{"entries" => entries}) when is_list(entries), do: {:ok, entries}
  defp whole(_), do: {:error, :invalid_proof}

  defp snapshot(entries, digest) do
    entries
    |> Enum.map(&Marker.from_document/1)
    |> Enum.reject(&is_nil/1)
    |> Marker.kept()
    |> Enum.reduce(digest, &Marker.digest/2)
  end

  @doc false
  def verify_manifest(host, public, manifest) do
    with %{
           "host" => ^host,
           "sequence" => n,
           "entry_hash" => <<hash::binary-size(64)>>,
           "snapshot_sha256" => <<digest::binary-size(64)>>
         }
         when map_size(manifest) == 5 and is_integer(n) and n > 0 <- manifest,
         :ok <- signed(public, @manifest, manifest) do
      {:ok, n, hash, digest}
    else
      _ -> {:error, :invalid_manifest}
    end
  end

  @doc """
  Verify a gateway's acknowledgement: the manifest's `host`, `sequence`, `entry_hash`
  and `snapshot_sha256`, with the `gateway` and `key_id` that signed it. The signature
  covers the domain `exos-journal-retention-ack/1`, a zero byte and their canonical
  JSON.
  """
  def verify_acknowledgement(public, manifest, acknowledgement) do
    bound = Map.drop(acknowledgement, ["gateway", "key_id", "signature"])

    with true <- bound == Map.delete(manifest, "signature"),
         :ok <- signed(public, @acknowledgement, acknowledgement) do
      :ok
    else
      _ -> {:error, :invalid_acknowledgement}
    end
  end

  defp cut(_, _, nil), do: {:ok, 0, @genesis, @genesis}
  defp cut(host, public, manifest), do: verify_manifest(host, public, manifest)

  defp anchor(_, _, nil), do: {:ok, 0, @genesis}

  defp anchor(host, public, %{"snapshot_sha256" => _} = manifest) do
    with {:ok, n, hash, _} <- verify_manifest(host, public, manifest), do: {:ok, n, hash}
  end

  defp anchor(host, public, previous), do: verify(host, public, previous)

  defp verify(host, public, %{"host" => host, "sequence" => n, "entry_hash" => hash} = cp)
       when map_size(cp) == 4 and is_integer(n) and n > 0 and byte_size(hash) == 64 do
    with :ok <- signed(public, @checkpoint, cp), do: {:ok, n, hash}
  end

  defp verify(_, _, _), do: {:error, :invalid_checkpoint}

  defp signed(public, domain, %{"signature" => sig} = document) when byte_size(sig) == 4412 do
    with {:ok, bytes} <- Base.url_decode64(sig, padding: false),
         :ok <- MLDSA65.verify(public, message(domain, Map.delete(document, "signature")), bytes) do
      :ok
    else
      _ -> {:error, :invalid_checkpoint}
    end
  end

  defp signed(_, _, _), do: {:error, :invalid_checkpoint}

  defp message(domain, fields), do: domain <> CanonicalJSON.encode!(fields)

  defp continuity(entries, from, hash, to, expected) do
    case Enum.reduce_while(entries, {from, hash}, &link/2) do
      {^to, ^expected} -> :ok
      {^to, _} -> {:error, :divergent_history}
      {:error, _} = error -> error
      _ -> {:error, :incomplete_proof}
    end
  end

  defp link(
         %{"sequence" => n, "previous_hash" => prev, "entry_hash" => current} = entry,
         {last, hash}
       ) do
    cond do
      n != last + 1 ->
        {:halt, {:error, :incomplete_proof}}

      prev != hash ->
        {:halt, {:error, :divergent_history}}

      current != Journal.document_hash(Map.delete(entry, "entry_hash")) ->
        {:halt, {:error, :invalid_proof}}

      true ->
        {:cont, {n, current}}
    end
  end
end
