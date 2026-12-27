defmodule ExOS.Providers.Bundle do
  @moduledoc """
  The packaged files of an enabled provider, `manifest.json` and its cassette, checked
  against each other and against the operator's entry.
  """
  alias ExOS.Providers.{Client, Contract, EnabledSet}
  # Tama Dex verifies a cassette from one snapshot of the file and only this module gives
  # out the documents of that snapshot. `TamaDEX.Cassette.verify/2` leaves them out.
  alias TamaDEX.Cassette.Reader

  @max_manifest 1_048_576

  @enforce_keys [:manifest, :cassette, :contracts]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          manifest: map(),
          cassette: %{name: String.t(), digest: String.t()},
          contracts: %{String.t() => Contract.t()}
        }

  @type failure ::
          :invalid_manifest
          | :provider_mismatch
          | :unsupported_protocol
          | :invalid_cassette
          | :cassette_mismatch
          | :operations_mismatch
          | {:invalid_contract, String.t()}

  @doc "Reads and verifies both files."
  @spec load(EnabledSet.entry()) :: {:ok, t()} | {:error, failure()}
  def load(entry) do
    with {:ok, manifest} <- manifest(entry.manifest),
         :ok <- identity(manifest, entry),
         :ok <- protocol(manifest),
         {:ok, verified} <- cassette(manifest["cassette"], entry.cassette),
         {:ok, contracts} <- contracts(verified.documents),
         :ok <- operations(manifest["operations"], contracts) do
      {:ok,
       %__MODULE__{
         manifest: manifest,
         cassette: %{name: verified.manifest.name, digest: verified.manifest.content_digest},
         contracts: Map.new(contracts, &{&1.operation_id, &1})
       }}
    end
  end

  defp manifest(path) do
    with :error <- EnabledSet.read_object(path, @max_manifest), do: {:error, :invalid_manifest}
  end

  defp identity(manifest, entry) do
    if manifest["provider"] == entry.provider and manifest["version"] == entry.version,
      do: :ok,
      else: {:error, :provider_mismatch}
  end

  defp protocol(%{"protocols" => protocols}) when is_list(protocols) do
    if Client.protocol() in protocols, do: :ok, else: {:error, :unsupported_protocol}
  end

  defp protocol(_), do: {:error, :invalid_manifest}

  defp cassette(%{"name" => name, "digest" => digest, "sha256" => sha256}, path) do
    with true <- is_binary(sha256) and Regex.match?(~r/\A[0-9a-f]{64}\z/, sha256),
         {:ok, %{manifest: %{name: ^name, content_digest: ^digest}} = verified} <-
           Reader.verify(path, sha256: sha256) do
      {:ok, verified}
    else
      false -> {:error, :invalid_manifest}
      {:ok, _} -> {:error, :cassette_mismatch}
      {:error, :sha256_mismatch} -> {:error, :cassette_mismatch}
      {:error, _} -> {:error, :invalid_cassette}
    end
  end

  defp cassette(_, _), do: {:error, :invalid_manifest}

  defp contracts(documents) do
    documents
    |> Enum.flat_map(& &1.operations)
    |> Enum.reduce_while({:ok, []}, fn operation, {:ok, contracts} ->
      case Contract.new(operation) do
        {:ok, contract} -> {:cont, {:ok, [contract | contracts]}}
        error -> {:halt, error}
      end
    end)
  end

  # Both lists must name the same operations and versions, each once.
  defp operations(listed, contracts) when is_list(listed) and contracts != [] do
    described =
      for contract <- contracts do
        %{
          "operation_id" => contract.operation_id,
          "contract_version" => contract.contract_version
        }
      end

    if Enum.sort(listed) == Enum.sort(described), do: :ok, else: {:error, :operations_mismatch}
  end

  defp operations(_, _), do: {:error, :operations_mismatch}
end
