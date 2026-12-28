defmodule ExOS.Provider.Upload do
  @moduledoc """
  Verifies a streamed body before any handler of the provider starts.

  A gateway ends a streamed body with a signed record, as the `gateway-assertions`
  capability defines. This Cowboy stream handler runs in front of the one that starts the
  request process. It writes the body to a file, holds back the last 3,365 bytes and checks
  them as that record. Only then does the request begin, with a body of known length and
  without the record. `:cowboy_req.read_body/2` and `Plug.Conn.read_body/2` work as usual
  and read the file. There is no way to the bytes before that, and no way to the record.

  The gateway's public key comes from core, which admitted the assertion, in
  `exos-gateway-key`. The assertion must verify with it too, so that a key cannot be used
  for another gateway's request.

  A body that fails is refused with `403 body_integrity`, and one that cannot be stored
  with `503 storage_low`, both in the form of core's own errors. The connection then closes,
  and the rest of the body is not wanted. If the connection ends before the body does, there
  is nobody to answer. No handler starts in any of these cases.

  Every body without a declared length has to be a streamed one, on every path. A body with
  a declared length and an inline digest passes through unchecked: that digest is the
  handler's to check.

  The Cowboy option `:exos_uploads` is the directory for the files. Without it every
  streamed body is refused. A file has no name from the moment it is open, so nothing is
  left behind, however the provider stops.
  """
  @behaviour :cowboy_stream

  require Logger

  @magic "exos-body-end/1" <> <<0>>
  @signature_bytes 3_309
  @record_bytes byte_size(@magic) + 8 + 32 + @signature_bytes
  @key_bytes 1_952
  # What `:auto` reads at once.
  @chunk_bytes 65_536

  # The messages are core's.
  @refusals %{
    body_integrity: {403, "the request body does not match the signed descriptor", false},
    storage_low: {503, "the host has too little free storage for new work", true}
  }

  @impl true
  def init(id, req, opts) do
    cond do
      assertion = streamed_assertion(req) -> begin(req, opts, assertion)
      req.has_body and req.body_length == :undefined -> refuse(:body_integrity)
      true -> start(id, req, opts, %{phase: :passing, file: nil})
    end
  end

  @impl true
  def data(id, fin, data, %{phase: :receiving} = state) do
    case write(state, data) do
      {:ok, state} when fin == :nofin ->
        {[flow: byte_size(data)], state}

      {:ok, state} ->
        if verified?(state), do: serve(id, state), else: refuse(:body_integrity, state)

      {:error, reason} ->
        Logger.warning("Could not store an upload: #{inspect(reason)}")
        refuse(:storage_low, state)
    end
  end

  def data(id, fin, data, state), do: next(:cowboy_stream.data(id, fin, data, state.next), state)

  @impl true
  def info(_, {:read_body, pid, ref, length, _period}, %{phase: :serving} = state) do
    size = if length == :auto, do: @chunk_bytes, else: length

    # An atom is greater than any number, so `:infinity` reads everything.
    case :file.pread(state.file, state.read, min(size, state.length - state.read)) do
      {:ok, bytes} ->
        answer(pid, ref, bytes, state)

      :eof ->
        answer(pid, ref, "", state)

      {:error, reason} ->
        {[{:internal_error, reason, ~c"A stored upload cannot be read."}], state}
    end
  end

  def info(_, _, %{phase: :receiving} = state), do: {[], state}
  def info(id, message, state), do: next(:cowboy_stream.info(id, message, state.next), state)

  @impl true
  def terminate(id, reason, state) do
    close(state)
    :cowboy_stream.terminate(id, reason, Map.get(state, :next, :undefined))
  end

  @impl true
  def early_error(id, reason, request, response, opts),
    do: :cowboy_stream.early_error(id, reason, request, response, opts)

  # Unverified. It only says how the body has to be checked.
  defp streamed_assertion(%{headers: headers}) do
    with "v1." <> rest <- headers["exos-assertion"],
         [payload, signature] <- String.split(rest, "."),
         {:ok, payload} <- decode(payload),
         {:ok, %{"body" => %{"streamed" => true}} = claims} <- Jason.decode(payload) do
      %{id: claims["id"], payload: payload, signature: signature}
    else
      _ -> nil
    end
  end

  defp begin(req, opts, assertion) do
    with directory when is_binary(directory) <- opts[:exos_uploads],
         true <- req.has_body and is_binary(assertion.id),
         {:ok, <<key::binary-size(@key_bytes)>>} <- decode(req.headers["exos-gateway-key"]),
         {:ok, signature} <- decode(assertion.signature),
         true <- signed?("exos-assertion/1", assertion.payload, signature, key) do
      case open(directory) do
        {:ok, file} ->
          {continue(req),
           %{
             phase: :receiving,
             id: assertion.id,
             key: key,
             file: file,
             hash: :crypto.hash_init(:sha256),
             length: 0,
             held: "",
             req: req,
             opts: opts
           }}

        {:error, reason} ->
          Logger.warning("Could not store an upload: #{inspect(reason)}")
          refuse(:storage_low)
      end
    else
      _ -> refuse(:body_integrity)
    end
  end

  # Cowboy asks for the body only when a handler reads it, and there is none yet.
  defp continue(%{headers: %{"expect" => _}}), do: [{:inform, 100, %{}}]
  defp continue(_), do: []

  defp open(directory) do
    name = "upload-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
    path = Path.join(directory, name)

    with {:ok, file} <- :file.open(path, [:raw, :binary, :read, :write, :exclusive]) do
      case File.rm(path) do
        :ok ->
          {:ok, file}

        error ->
          :file.close(file)
          error
      end
    end
  end

  # Everything but the last bytes, which may be the record.
  defp write(state, data) do
    held = state.held <> data

    case byte_size(held) - @record_bytes do
      size when size > 0 ->
        <<bytes::binary-size(^size), held::binary>> = held

        with :ok <- :file.write(state.file, bytes) do
          hash = :crypto.hash_update(state.hash, bytes)
          {:ok, %{state | held: held, hash: hash, length: state.length + size}}
        end

      _ ->
        {:ok, %{state | held: held}}
    end
  end

  defp verified?(%{length: length} = state) do
    digest = :crypto.hash_final(state.hash)

    case state.held do
      <<@magic, ^length::64, ^digest::binary-size(32), signature::binary>> ->
        signed = [state.id, 0, Integer.to_string(length), 0, Base.encode16(digest, case: :lower)]
        signed?("exos-body/1", signed, signature, state.key)

      _ ->
        false
    end
  end

  defp signed?(domain, message, signature, key) do
    byte_size(signature) == @signature_bytes and
      :crypto.verify(:mldsa65, :none, IO.iodata_to_binary([domain, 0, message]), signature, key)
  end

  defp serve(id, %{req: req, length: length} = state) do
    headers =
      req.headers
      |> Map.drop(~w(expect exos-gateway-key))
      |> Map.put("content-length", Integer.to_string(length))

    req = %{req | headers: headers, has_body: length > 0, body_length: length}
    start(id, req, state.opts, %{phase: :serving, file: state.file, length: length, read: 0})
  end

  defp start(id, req, opts, state) do
    {commands, next} = :cowboy_stream.init(id, req, opts)
    {commands, Map.put(state, :next, next)}
  end

  # What `:cowboy_req.read_body/2` waits for.
  defp answer(pid, ref, bytes, state) do
    state = %{state | read: state.read + byte_size(bytes)}

    if state.read == state.length,
      do: send(pid, {:request_body, ref, :fin, state.length, bytes}),
      else: send(pid, {:request_body, ref, :nofin, bytes})

    {[], state}
  end

  # Cowboy still takes what the sender is sending for a second after this, so that the
  # answer is not lost.
  defp refuse(code, state \\ %{file: nil}) do
    close(state)
    {status, message, retryable} = @refusals[code]
    body = Jason.encode!(%{error: %{code: code, message: message, retryable: retryable}})

    headers = %{
      "content-type" => "application/json",
      "content-length" => Integer.to_string(byte_size(body)),
      "connection" => "close"
    }

    {[{:response, status, headers, body}, :stop], %{phase: :refused, file: nil}}
  end

  defp close(%{file: nil}), do: :ok
  defp close(%{file: file}), do: :file.close(file)

  defp next({commands, next}, state), do: {commands, %{state | next: next}}

  defp decode(nil), do: :error

  # One spelling only, as in core.
  defp decode(encoded) do
    with {:ok, bytes} <- Base.url_decode64(encoded, padding: false),
         ^encoded <- Base.url_encode64(bytes, padding: false) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end
end
