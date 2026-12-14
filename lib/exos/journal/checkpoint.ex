defmodule ExOS.Journal.Checkpoint do
  @moduledoc """
  ML-DSA-65 witnesses for exos-journal/1. A signature authenticates a tip.
  A caller advances its independently retained tip only after validating
  every link through the new one. A filtered page is insufficient evidence.
  """
  alias ExOS.{CanonicalJSON, Journal, Repo, UUIDv7}
  alias ExOS.Journal.Writer
  alias Teals.MLDSA65

  @domain "exos-journal-checkpoint/1" <> <<0>>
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

    with {:ok, sig} <- MLDSA65.sign(key, message(fields)) do
      proof = Map.put(fields, "signature", Base.url_encode64(sig, padding: false))
      row = %{id: UUIDv7.generate(), host: host, document: CanonicalJSON.encode!(proof)}

      {1, _} =
        Repo.insert_all("journal_checkpoints", [row],
          on_conflict: {:replace, [:document]},
          conflict_target: [:host]
        )

      {:ok, proof}
    end
  end

  @doc """
  Verify decoded checkpoint and entry documents against a pinned host and
  public key. Supply nil only when verifying from genesis. On any error keep
  the saved checkpoint and report the failure.
  """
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

  defp anchor(_, _, nil), do: {:ok, 0, @genesis}
  defp anchor(host, public, previous), do: verify(host, public, previous)

  defp verify(
         host,
         public,
         %{"host" => host, "signature" => sig, "sequence" => n, "entry_hash" => hash} = cp
       )
       when map_size(cp) == 4 and is_integer(n) and n > 0 and byte_size(hash) == 64 and
              byte_size(sig) == 4412 do
    with {:ok, bytes} <- Base.url_decode64(sig, padding: false),
         :ok <- MLDSA65.verify(public, message(Map.delete(cp, "signature")), bytes) do
      {:ok, n, hash}
    else
      _ -> {:error, :invalid_checkpoint}
    end
  end

  defp verify(_, _, _), do: {:error, :invalid_checkpoint}

  defp message(fields), do: @domain <> CanonicalJSON.encode!(fields)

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
