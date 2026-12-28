defmodule ExOS.Provider.Upload do
  @moduledoc """
  Verifies the body of every routed request before any handler of the provider starts.

  The assertion binds the body, as the `gateway-assertions` capability defines. This Cowboy
  stream handler runs in front of the one that starts the request process. Only when the
  body has verified does the request begin. `:cowboy_req.read_body/2` and
  `Plug.Conn.read_body/2` work as usual. There is no way to the bytes before that.

    * An **inline** body has at most 4 MiB. It must have the length and the SHA-256 that the
      assertion names. It waits in memory, so that no small secret is written to the disk.
    * A **streamed** body ends with a signed record of 3,365 bytes. The body is written to a
      file and those last bytes are held back. The request gets a body of known length,
      without the record.

  A routed request with a body and no assertion is refused. The requests of core under
  `/provider/` have no assertion. Their body needs a declared length and is not checked.

  The gateway's public key for the record comes from core, which admitted the assertion, in
  `exos-gateway-key`. The assertion must verify with it too, so that a key cannot be used
  for another gateway's request.

  A body that fails is refused with `403 body_integrity`, and one that cannot be stored
  with `503 storage_low`, both in the form of core's own errors. The connection then closes,
  and the rest of the body is not wanted. If the connection ends before the body does, there
  is nobody to answer. No handler starts in any of these cases.

  So this handler reports the outcome of such a request to the `ExOS.Provider.Outcomes` in
  the Cowboy option `:exos_outcomes`: with the status that was sent, or none if the body
  never ended. A handler that did start reports for itself.

  The Cowboy option `:exos_uploads` has the directory for the files, the most bytes that all
  of them together may have, and a counter of what they have now (`uploads/1`). Without it
  every streamed body is refused. The provider's receipts are in the same directory, so
  uploads must not fill the disk. A file has no name from the moment it is open, so nothing
  is left behind, however the provider stops.
  """
  @behaviour :cowboy_stream

  require Logger
  alias ExOS.Provider.Outcomes

  @magic "exos-body-end/1" <> <<0>>
  @signature_bytes 3_309
  @record_bytes byte_size(@magic) + 8 + 32 + @signature_bytes
  @key_bytes 1_952
  @max_inline 4_194_304
  @empty_sha256 Base.encode16(:crypto.hash(:sha256, ""), case: :lower)
  # A path with an escape or a dot may lead somewhere else, so it does not count.
  @protocol_path ~r"\A/provider/[^.%]*\z"
  # What `:auto` reads at once.
  @chunk_bytes 65_536

  # The messages are core's.
  @refusals %{
    body_integrity: {403, "the request body does not match the signed descriptor", false},
    storage_low: {503, "the host has too little free storage for new work", true}
  }

  @doc "The option `:exos_uploads` for files in `directory` with at most `limit` bytes."
  def uploads(directory, limit) when is_binary(directory) and is_integer(limit) and limit > 0,
    do: %{directory: directory, limit: limit, staged: :atomics.new(1, [])}

  @impl true
  def init(id, req, opts) do
    if req.path =~ @protocol_path do
      if req.body_length == :undefined, do: refuse(:body_integrity), else: pass(id, req, opts)
    else
      {commands, state} = routed(id, req, opts)
      {commands, Map.put(state, :report, {opts[:exos_outcomes], sequence(req)})}
    end
  end

  defp routed(id, req, opts) do
    case assertion(req) do
      %{body: %{"streamed" => true}} = assertion -> receive_streamed(req, opts, assertion)
      assertion when req.has_body -> receive_inline(req, opts, assertion)
      nil -> pass(id, req, opts)
      %{body: %{"length" => 0, "sha256" => @empty_sha256}} -> pass(id, req, opts)
      _ -> refuse(:body_integrity)
    end
  end

  defp pass(id, req, opts), do: start(id, req, opts, %{phase: :passing, file: nil})

  @impl true
  def data(id, fin, data, %{phase: :receiving} = state) do
    case write(state, data) do
      {:ok, state} when fin == :nofin ->
        {[flow: byte_size(data)], state}

      {:ok, state} ->
        if verified?(state, :crypto.hash_final(state.hash)),
          do: serve(id, state),
          else: refuse(:body_integrity, state)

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
    case read(state, min(size, state.length - state.read)) do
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
    report(state)
    :cowboy_stream.terminate(id, reason, Map.get(state, :next, :undefined))
  end

  @impl true
  def early_error(id, reason, request, response, opts),
    do: :cowboy_stream.early_error(id, reason, request, response, opts)

  # The admission, which the router names. Without one ExOS could not match an outcome.
  defp sequence(req) do
    with text when is_binary(text) <- req.headers["exos-journal-sequence"],
         true <- text =~ ~r/\A[1-9][0-9]{0,15}\z/,
         sequence = String.to_integer(text),
         true <- sequence <= Outcomes.max_sequence() do
      sequence
    else
      _ -> nil
    end
  end

  # Cowboy ends each stream once, after it has sent the answer.
  defp report(%{phase: phase, report: {outcomes, sequence}} = state)
       when phase in [:receiving, :refused] and outcomes != nil and sequence != nil do
    Outcomes.report(outcomes, sequence, state[:status])
  catch
    # Cowboy would log the state with the exit, and the state has bytes of the body.
    :exit, _ -> Logger.error("The outcome of request #{sequence} could not be reported.")
  end

  defp report(_), do: :ok

  # Unverified. It only says how the body has to be checked.
  defp assertion(%{headers: headers}) do
    with "v1." <> rest <- headers["exos-assertion"],
         [payload, signature] <- String.split(rest, "."),
         {:ok, payload} <- decode(payload),
         {:ok, %{"body" => body} = claims} <- Jason.decode(payload) do
      %{body: body, id: claims["id"], payload: payload, signature: signature}
    else
      _ -> nil
    end
  end

  # Cowboy keeps to a declared length, so only the digest is left to check at the end.
  defp receive_inline(%{body_length: length} = req, opts, %{
         body: %{"length" => length, "sha256" => sha256}
       })
       when length <= @max_inline do
    {continue(req), receiving(req, opts, %{sha256: sha256, file: nil, bytes: []})}
  end

  defp receive_inline(_, _, _), do: refuse(:body_integrity)

  defp receive_streamed(req, opts, assertion) do
    with %{directory: directory} = uploads <- opts[:exos_uploads],
         true <- req.has_body and is_binary(assertion.id),
         {:ok, <<key::binary-size(@key_bytes)>>} <- decode(req.headers["exos-gateway-key"]),
         {:ok, signature} <- decode(assertion.signature),
         true <- signed?("exos-assertion/1", assertion.payload, signature, key) do
      case open(directory) do
        {:ok, file} ->
          state = %{id: assertion.id, key: key, file: file, uploads: uploads, held: ""}
          {continue(req), receiving(req, opts, state)}

        {:error, reason} ->
          Logger.warning("Could not store an upload: #{inspect(reason)}")
          refuse(:storage_low)
      end
    else
      _ -> refuse(:body_integrity)
    end
  end

  defp receiving(req, opts, state) do
    hash = :crypto.hash_init(:sha256)
    Map.merge(state, %{phase: :receiving, hash: hash, length: 0, req: req, opts: opts})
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

  defp write(%{file: nil} = state, data),
    do: {:ok, taken(%{state | bytes: [state.bytes | data]}, data)}

  # Everything but the last bytes, which may be the record.
  defp write(state, data) do
    held = state.held <> data

    case byte_size(held) - @record_bytes do
      size when size > 0 ->
        <<bytes::binary-size(^size), held::binary>> = held

        with :ok <- stage(state, bytes, size), do: {:ok, taken(%{state | held: held}, bytes)}

      _ ->
        {:ok, %{state | held: held}}
    end
  end

  # The room is taken before the bytes are written, for all uploads together.
  defp stage(%{file: file, uploads: %{staged: staged, limit: limit}}, bytes, size) do
    result =
      if :atomics.add_get(staged, 1, size) > limit,
        do: {:error, :limit},
        else: :file.write(file, bytes)

    if result != :ok, do: :atomics.sub(staged, 1, size)
    result
  end

  defp taken(state, bytes) do
    hash = :crypto.hash_update(state.hash, bytes)
    %{state | hash: hash, length: state.length + byte_size(bytes)}
  end

  defp verified?(%{sha256: sha256}, digest), do: Base.encode16(digest, case: :lower) == sha256

  defp verified?(%{length: length} = state, digest) do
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

  defp serve(id, %{req: req, opts: opts, length: length} = state) do
    headers =
      req.headers
      |> Map.drop(~w(expect exos-gateway-key))
      |> Map.put("content-length", Integer.to_string(length))

    req = %{req | headers: headers, has_body: length > 0, body_length: length}

    state =
      state
      |> Map.take([:file, :uploads, :length])
      |> Map.merge(%{phase: :serving, read: 0, bytes: IO.iodata_to_binary(state[:bytes] || [])})

    start(id, req, opts, state)
  end

  defp read(%{file: nil} = state, size), do: {:ok, binary_part(state.bytes, state.read, size)}
  defp read(state, size), do: :file.pread(state.file, state.read, size)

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

    state =
      state |> Map.take([:report]) |> Map.merge(%{phase: :refused, status: status, file: nil})

    {[{:response, status, headers, body}, :stop], state}
  end

  defp close(%{file: nil}), do: :ok

  defp close(%{file: file, uploads: %{staged: staged}, length: length}) do
    :file.close(file)
    :atomics.sub(staged, 1, length)
  end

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
