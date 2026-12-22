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

  @doc """
  Seals `bytes` and passes the content to `append`, which writes the entry. If the
  reader key rotates in between, `append` returns `:reader_key_changed` with nothing
  written, and the bytes are sealed again to the new key.

  With `nil` there is nothing to seal, but a reader key is still required, because
  the caller is about to do work whose response must be recorded.
  """
  @spec with_sealed(binary() | nil, (t() | nil -> result)) ::
          result | {:error, :reader_key_unavailable}
        when result: term()
  def with_sealed(bytes, append), do: with_sealed(bytes, append, 3)

  defp with_sealed(_, _, 0), do: {:error, :reader_key_unavailable}

  defp with_sealed(bytes, append, attempts) do
    with {:ok, content} <- if(bytes, do: seal(bytes), else: require_reader()) do
      case append.(content) do
        {:error, :reader_key_changed} -> with_sealed(bytes, append, attempts - 1)
        result -> result
      end
    end
  end

  @doc "Refuses without a current reader key. Returns no content otherwise."
  @spec require_reader() :: {:ok, nil} | {:error, :reader_key_unavailable}
  def require_reader do
    case Keys.current() do
      {:ok, %Seed{reader: %{}}} -> {:ok, nil}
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
