defmodule ExOS.ProviderKit.Body do
  @moduledoc """
  What the journal needs of a body, collected while the bytes pass.

  A body of at most 64 KiB is kept until it is sealed. It never has a digest, which would
  confirm a guess at it. Of a larger one only the length and the SHA-256 are kept.
  """
  alias ExOS.ProviderKit.Seal

  @kept 65_536

  defstruct length: 0, bytes: [], hash: nil

  @type t :: %__MODULE__{length: non_neg_integer(), bytes: iodata() | nil, hash: term()}

  @doc "The largest body that is kept."
  def kept, do: @kept

  def new, do: %__MODULE__{hash: :crypto.hash_init(:sha256)}

  @spec add(t(), iodata()) :: t()
  def add(%__MODULE__{} = body, data) do
    length = body.length + IO.iodata_length(data)
    bytes = if body.bytes && length <= @kept, do: [body.bytes | data]
    %{body | length: length, bytes: bytes, hash: :crypto.hash_update(body.hash, data)}
  end

  @doc "Counts what is never kept."
  def counter, do: %{new() | bytes: nil}

  @doc "The length, and the SHA-256 if that cannot confirm a guess at a short secret."
  @spec size(t()) :: map()
  def size(%__MODULE__{length: length}) when length <= @kept, do: %{"length" => length}
  def size(%__MODULE__{} = body), do: describe(%{body | bytes: nil}, nil)

  @doc "The SHA-256 of all bytes."
  def digest(%__MODULE__{hash: hash}), do: :crypto.hash_final(hash)

  @doc "The body as a record has it, sealed to `reader` if it is short."
  @spec describe(t(), Seal.reader() | nil) :: map()
  def describe(%__MODULE__{length: 0}, _), do: %{"length" => 0}

  def describe(%__MODULE__{length: length, bytes: nil} = body, _),
    do: %{"length" => length, "sha256" => Base.encode16(digest(body), case: :lower)}

  def describe(%__MODULE__{length: length, bytes: bytes}, reader) do
    with %{} <- reader, {:ok, content} <- Seal.content(reader, IO.iodata_to_binary(bytes)) do
      %{"length" => length, "content" => content}
    else
      _ -> %{"length" => length, "omitted" => "reader_key_unavailable"}
    end
  end
end
