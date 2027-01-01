defmodule ExOS.ProviderKit.Upload do
  @moduledoc """
  Verifies the body of every routed request before any handler of the provider starts.

  The assertion binds the body, as the `gateway-assertions` capability defines. This Cowboy
  stream handler runs in front of the one that starts the request process. Only when the
  body has verified does the request begin. `:cowboy_req.read_body/2` and
  `Plug.Conn.read_body/2` work as usual. There is no way to the bytes before that.

    * An **inline** body has at most 4 MiB. It must have the length and the SHA-256 that the
      assertion names. It waits in memory, so that no small secret is written to the disk.
    * A **streamed** body ends with a signed record of 3,365 bytes. Those last bytes are held
      back, and the request gets a body of known length without them. The body waits in memory
      up to 64 KiB, for the same reason, and is written to a file only once it is larger.

  A routed request with a body and no assertion is refused. The requests of core under
  `/provider/` have no assertion. Their body needs a declared length and is not checked.

  The gateway's public key for the record comes from core, which admitted the assertion, in
  `exos-gateway-key`. The assertion must verify with it too, so that a key cannot be used
  for another gateway's request.

  A body that fails is refused with `403 body_integrity`, and one that cannot be stored
  with `503 storage_low`, both in the form of core's own errors. The connection then closes,
  and the rest of the body is not wanted. If the connection ends before the body does, there
  is nobody to answer. No handler starts in any of these cases.

  If the Cowboy option `:exos_outcomes` names an `ExOS.ProviderKit.Outcomes`, every routed
  request also needs an admission, or it is refused with `403 admission_required`. One that
  changes something is refused with `503 reader_key_unavailable` while ExOS has given no
  reader key, and with `503 storage_low` while outcomes cannot be written. So is every
  upgrade, unless the provider's `:reports_only` says that the client can only listen. Both
  are checked before the body and again before the handler starts.

  When the handler starts, the command `{:exos_started, body}` tells `ExOS.ProviderKit.Recorder`
  so, which reports the outcomes and always stands in front.

  The Cowboy option `:exos_uploads` has the directory for the files, the most bytes that all
  of them together may have, and a counter of what they have now (`uploads/1`). Without it
  every streamed body is refused. The provider's receipts are in the same directory, so
  uploads must not fill the disk. A file has no name from the moment it is open, so nothing
  is left behind, however the provider stops. An upload gives its room back before its
  handler gets the last byte. If the handler does not read that far, it does so when the
  request ends.
  """
  @behaviour :cowboy_stream

  require Logger
  alias ExOS.ProviderKit.{Body, Outcomes, Routed}

  @magic "exos-body-end/1" <> <<0>>
  @signature_bytes 3_309
  @record_bytes byte_size(@magic) + 8 + 32 + @signature_bytes
  @key_bytes 1_952
  @max_inline 4_194_304
  @empty_sha256 Base.encode16(:crypto.hash(:sha256, ""), case: :lower)
  # What `:auto` reads at once.
  @chunk_bytes 65_536

  # The messages are core's.
  @refusals %{
    admission_required: {403, "the request was not admitted by ExOS", false},
    body_integrity: {403, "the request body does not match the signed descriptor", false},
    reader_key_unavailable: {503, "no reader key is provisioned to seal the request", true},
    storage_low: {503, "the host has too little free storage for new work", true}
  }

  @doc "The option `:exos_uploads` for files in `directory` with at most `limit` bytes."
  def uploads(directory, limit) when is_binary(directory) and is_integer(limit) and limit > 0,
    do: %{directory: directory, limit: limit, staged: :atomics.new(1, [])}

  @impl true
  def init(id, req, opts) do
    if Routed.request?(req) do
      case allowed(req, opts) do
        :ok -> routed(id, req, opts)
        {:error, code} -> refuse(code)
      end
    else
      if req.body_length == :undefined,
        do: refuse(:body_integrity),
        else: start(id, req, opts, %{phase: :passing, file: nil})
    end
  end

  # A provider without outcomes has nothing to report to.
  defp allowed(req, opts) do
    outcomes = opts[:exos_outcomes]

    cond do
      is_nil(outcomes) -> :ok
      is_nil(Routed.sequence(req)) -> {:error, :admission_required}
      Routed.changes?(req) or other_upgrade?(req, opts) -> Outcomes.ready(outcomes)
      true -> :ok
    end
  end

  # A client can change something on it, or the provider does not know it.
  defp other_upgrade?(req, opts),
    do: Routed.upgrade?(req) and not opts.exos_upgrades.reports_only.(req)

  defp routed(id, req, opts) do
    case assertion(req) do
      %{body: %{"streamed" => true}} = assertion -> receive_streamed(req, opts, assertion)
      assertion when req.has_body -> receive_inline(req, opts, assertion)
      nil -> pass(id, req, opts)
      %{body: %{"length" => 0, "sha256" => @empty_sha256}} -> pass(id, req, opts)
      _ -> refuse(:body_integrity)
    end
  end

  defp pass(id, req, opts),
    do: id |> start(req, opts, %{phase: :passing, file: nil}) |> started(Body.new())

  # `Recorder` takes this command out again.
  defp started({commands, state}, body), do: {[{:exos_started, body} | commands], state}

  @impl true
  def data(id, fin, data, %{phase: :receiving} = state) do
    case write(state, data) do
      {:ok, state} when fin == :nofin ->
        {[flow: byte_size(data)], state}

      {:ok, state} ->
        with {:verified, true} <- {:verified, verified?(state, Body.digest(state.body))},
             :ok <- allowed(state.req, state.opts) do
          serve(id, state)
        else
          {:verified, false} -> refuse(:body_integrity, state)
          {:error, code} -> refuse(code, state)
        end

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
    :cowboy_stream.terminate(id, reason, Map.get(state, :next, :undefined))
  end

  @impl true
  def early_error(id, reason, request, response, opts),
    do: :cowboy_stream.early_error(id, reason, request, response, opts)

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
    {continue(req), receiving(req, opts, %{sha256: sha256})}
  end

  defp receive_inline(_, _, _), do: refuse(:body_integrity)

  defp receive_streamed(req, opts, assertion) do
    with %{} = uploads <- opts[:exos_uploads],
         true <- req.has_body and is_binary(assertion.id),
         {:ok, <<key::binary-size(@key_bytes)>>} <- decode(req.headers["exos-gateway-key"]),
         {:ok, signature} <- decode(assertion.signature),
         true <- signed?("exos-assertion/1", assertion.payload, signature, key) do
      state = %{id: assertion.id, key: key, uploads: uploads, held: ""}
      {continue(req), receiving(req, opts, state)}
    else
      _ -> refuse(:body_integrity)
    end
  end

  defp receiving(req, opts, state) do
    common = %{phase: :receiving, file: nil, room: 0, bytes: [], req: req, opts: opts}
    state |> Map.merge(common) |> Map.put(:body, Body.new())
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
  defp write(%{held: held} = state, data) do
    held = held <> data

    case byte_size(held) - @record_bytes do
      size when size > 0 ->
        <<bytes::binary-size(^size), held::binary>> = held
        with {:ok, state} <- stage(%{state | held: held}, bytes), do: {:ok, taken(state, bytes)}

      _ ->
        {:ok, %{state | held: held}}
    end
  end

  # An inline body.
  defp write(state, data), do: {:ok, taken(%{state | bytes: [state.bytes | data]}, data)}

  # A short body is not written to the disk.
  defp stage(%{file: nil} = state, bytes) do
    kept = [state.bytes | bytes]

    if state.body.length + byte_size(bytes) <= Body.kept() do
      {:ok, %{state | bytes: kept}}
    else
      with {:ok, file} <- open(state.uploads.directory),
           {:error, _} = error <- stage(%{state | file: file, bytes: []}, kept) do
        :file.close(file)
        error
      end
    end
  end

  # The room is taken before the bytes are written, for all uploads together.
  defp stage(%{file: file, uploads: %{staged: staged, limit: limit}} = state, bytes) do
    size = IO.iodata_length(bytes)

    result =
      if :atomics.add_get(staged, 1, size) > limit,
        do: {:error, :limit},
        else: :file.write(file, bytes)

    if result == :ok do
      {:ok, %{state | room: state.room + size}}
    else
      :atomics.sub(staged, 1, size)
      result
    end
  end

  defp taken(state, bytes), do: %{state | body: Body.add(state.body, bytes)}

  defp verified?(%{sha256: sha256}, digest), do: Base.encode16(digest, case: :lower) == sha256

  defp verified?(%{body: %{length: length}} = state, digest) do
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

  defp serve(id, %{req: req, opts: opts, body: %{length: length} = body} = state) do
    headers =
      req.headers
      |> Map.drop(~w(expect exos-gateway-key))
      |> Map.put("content-length", Integer.to_string(length))

    req = %{req | headers: headers, has_body: length > 0, body_length: length}

    state =
      state
      |> Map.take([:file, :uploads, :room])
      |> Map.merge(%{phase: :serving, read: 0, length: length})
      |> Map.put(:bytes, IO.iodata_to_binary(state.bytes))

    id |> start(req, opts, state) |> started(body)
  end

  # Everything has been read, and nothing is kept.
  defp read(%{read: length, length: length}, _), do: {:ok, ""}
  defp read(%{file: nil} = state, size), do: {:ok, binary_part(state.bytes, state.read, size)}
  defp read(state, size), do: :file.pread(state.file, state.read, size)

  defp start(id, req, opts, state) do
    {commands, next} = :cowboy_stream.init(id, req, opts)
    {commands, Map.put(state, :next, next)}
  end

  # What `:cowboy_req.read_body/2` waits for.
  defp answer(pid, ref, bytes, state) do
    state = %{state | read: state.read + byte_size(bytes)}

    if state.read == state.length do
      # Before the last bytes are sent. The client can have its answer long before
      # `terminate/3`, and its next upload may need the room.
      close(state)
      send(pid, {:request_body, ref, :fin, state.length, bytes})
      {[], %{state | file: nil, room: 0, bytes: ""}}
    else
      send(pid, {:request_body, ref, :nofin, bytes})
      {[], state}
    end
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

  defp close(%{file: file, uploads: %{staged: staged}, room: room}) do
    :file.close(file)
    :atomics.sub(staged, 1, room)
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
