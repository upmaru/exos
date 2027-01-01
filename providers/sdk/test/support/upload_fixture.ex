defmodule ExOS.ProviderKit.UploadFixture do
  @moduledoc """
  Signs streamed uploads as a gateway does. The signatures are OTP's own. The shared
  vector, which OpenSSL signed, is in `ExOS.ProviderKit.UploadTest`.
  """
  import ExOS.ProviderKit.Fixture, only: [head: 3]

  @doc "A new gateway key."
  def key do
    {public, private} = :crypto.generate_key(:mldsa65, [])
    %{public: public, private: private}
  end

  @doc "The head of an upload, and its body with the record. `opts` replace any part."
  def wire(context, body, opts \\ []) do
    id = Keyword.get(opts, :id, "upload-0000000001")
    assertion = Keyword.get_lazy(opts, :assertion, fn -> assertion(context, id) end)
    key = Keyword.get(opts, :key, encode(context.public))
    body = body <> Keyword.get_lazy(opts, :record, fn -> record(context, id, body) end)

    {framing, body} =
      case Keyword.get(opts, :framing, :chunked) do
        :length ->
          {{"content-length", "#{byte_size(body)}"}, body}

        :chunked ->
          {{"transfer-encoding", "chunked"},
           [chunks(body, Keyword.get(opts, :chunk, 65_536)), "0\r\n\r\n"]}
      end

    headers =
      for {name, value} <- [{"exos-assertion", assertion}, {"exos-gateway-key", key}, framing],
          value,
          do: {name, value}

    path = Keyword.get(opts, :path, "/images/load")

    [
      head(Keyword.get(opts, :method, "POST"), path, headers ++ Keyword.get(opts, :headers, [])),
      body
    ]
  end

  defp chunks("", _), do: []

  defp chunks(body, size) do
    size = min(size, byte_size(body))
    <<chunk::binary-size(^size), rest::binary>> = body
    [Integer.to_string(size, 16), "\r\n", chunk, "\r\n" | chunks(rest, size)]
  end

  @doc "An assertion with only the claims that a receiver of the body reads."
  def assertion(context, id, body \\ %{"streamed" => true}) do
    payload = Jason.encode!(%{"id" => id, "body" => body})
    signature = sign(context, ["exos-assertion/1", 0, payload])
    "v1.#{encode(payload)}.#{encode(signature)}"
  end

  @doc "What `wire/3` needs for an inline body: a length, no record and an assertion of `signed`."
  def inline(context, signed) do
    digest = Base.encode16(:crypto.hash(:sha256, signed), case: :lower)
    claim = %{"length" => byte_size(signed), "sha256" => digest}
    [assertion: assertion(context, "inline-0000000001", claim), record: "", framing: :length]
  end

  @doc "The signed record that ends a streamed body."
  def record(context, id, body) do
    digest = :crypto.hash(:sha256, body)
    length = byte_size(body)
    hex = Base.encode16(digest, case: :lower)
    signature = sign(context, ["exos-body/1", 0, id, 0, "#{length}", 0, hex])
    <<"exos-body-end/1", 0, length::64, digest::binary, signature::binary>>
  end

  defp sign(context, message),
    do: :crypto.sign(:mldsa65, :none, IO.iodata_to_binary(message), context.private)

  @doc "Base64url without padding, as every signed value here."
  def encode(bytes), do: Base.url_encode64(bytes, padding: false)
  def decode(text), do: Base.url_decode64!(text, padding: false)
end
