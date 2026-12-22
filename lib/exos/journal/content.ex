defmodule ExOS.Journal.Content do
  @moduledoc """
  Content sealed to the gateway's reader key, stored beside its journal entry.

  Call `seal/1` before entering the journal writer and pass the result as the
  `:content` of an append. The plaintext never reaches the writer or the
  database, and core has no key that opens the envelope.

  The entry chains the SHA-256 of the envelope in `content_sha256`. It does not
  hash the plaintext, because that would let anyone with a copy of the database
  confirm a guess at short content. Its metadata holds the content ID, plaintext
  length and reader key ID. The ID is part of the seal's context, so an envelope
  opens only as the content of the entry that names it.
  """

  use ExOS.Schema

  alias ExOS.Crypto.Seal
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.UUIDv7

  schema "journal_contents" do
    field(:journal_sequence, :integer)
    field(:sealed, :string)
    field(:length, :integer, virtual: true)
    field(:key_id, :string, virtual: true)
  end

  @type t :: %__MODULE__{}

  @doc """
  Seals one item to the current reader key. Without one it refuses, so a caller
  that must record content learns this before it starts any work.
  """
  @spec seal(binary()) :: {:ok, t()} | {:error, :reader_key_unavailable}
  def seal(content) when is_binary(content) do
    id = UUIDv7.generate()

    with {:ok, %Seed{reader: %{} = reader, host_id: host}} <- Keys.current(),
         {:ok, sealed} <- Seal.seal(reader.public_key, context(host, id), content) do
      {:ok,
       %__MODULE__{id: id, sealed: sealed, length: byte_size(content), key_id: reader.key_id}}
    else
      _ -> {:error, :reader_key_unavailable}
    end
  end

  @doc "The seal context. A slash cannot occur in a host ID or a provider ID."
  @spec context(String.t(), String.t()) :: String.t()
  def context(host, id), do: "journal/#{host}/#{id}"

  @doc false
  def reference(%__MODULE__{id: id, length: length, key_id: key_id}),
    do: %{"id" => id, "length" => length, "key_id" => key_id}

  @doc false
  def digest(%__MODULE__{sealed: sealed}),
    do: :crypto.hash(:sha256, sealed) |> Base.encode16(case: :lower)
end
