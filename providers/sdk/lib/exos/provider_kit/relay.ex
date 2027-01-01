defmodule ExOS.ProviderKit.Relay do
  @moduledoc """
  Stands between the client and the workload library on an upgraded connection, and reports
  its opening, its closing and the parts of a terminal.

  Cowboy hands the connection to a protocol module of the library and forgets it. With this
  module in front, the library gets one end of a local socket pair instead, and the bytes
  are copied between its other end and the client. So the SDK sees both directions of every
  kind of upgrade, and the library stays as it is.

  Each direction has a process that reads, waits until the bytes are recorded, writes, and
  only then reads again. So a slow side slows the other one down, and nothing piles up here.
  The end of one direction is passed on as such, and the other goes on.

  A side that is gone may have left bytes that nobody has read yet. They are still passed on,
  also if something could not be written to that side any more. `:gen_tcp` cannot do that: it
  closes a socket after a failed write, with everything that waits in it. So the relay uses
  `:socket` for its own ends.

  The relay ends the connection itself with one of these reasons:

    * `reader_key_withdrawn`, unless the connection only reports
    * `provider_stopped`, which `ExOS.ProviderKit.Drain` asks for
    * the reason that the provider gives to `ExOS.ProviderKit.Server.close/3`

  Otherwise it is `client_closed` if the client ended first and there was nothing more for it
  after that, and `backend_closed` if not. Nobody can tell this for sure. It is `output_lost`
  if the client did not take all that the library had for it. `failed` means that the
  library's process crashed.
  """
  require Logger
  alias ExOS.ProviderKit.{Body, Frames, Outcomes, Seal, Terminal}

  @connect_ms 5_000
  @read_bytes 65_536
  # Those that end by themselves.
  @ended ~w(client_closed backend_closed output_lost)
  @options [:binary, active: false, exit_on_close: false, packet: :raw, buffer: 65_536]
  @names %{0 => "received", 1 => "sent"}

  @typedoc """
  What the relay has to know: the `:outcomes`, the registry `:open`, the stream's `:id` there,
  the `:sequence` of the admission, the `:kind`, the body of the `:request`, whether it is a
  `:websocket`, the `:directory` for the socket pair, `:part_ms` and `:flush_ms`.
  """
  @type info :: map()

  @doc "Cowboy calls this in the connection's process, in place of the library's `module`."
  @spec takeover(pid(), term(), term(), module(), map(), binary(), {module(), term(), info()}) ::
          no_return()
  def takeover(parent, ref, client, transport, opts, early, {module, state, info}) do
    connection = self()

    {relay, monitor} =
      spawn_monitor(fn ->
        run(connection, info)
        # A normal exit would leave a copy that waits for `:recorded` alive, with its bytes.
        exit(:shutdown)
      end)

    receive do
      {^relay, :ready} -> Process.demonitor(monitor, [:flush])
      {:DOWN, ^monitor, _, _, _} -> exit(:shutdown)
    end

    # The relay is there now, so `Drain` does not need this process any more.
    Registry.unregister_match(info.open, :open, info.id)
    {inner, library} = pair(info.directory)
    # If the client has already gone, the relay sees that.
    _ = transport.setopts(client, active: false, exit_on_close: false, buffer: 65_536)
    _ = transport.controlling_process(client, relay)
    :ok = :gen_tcp.controlling_process(inner, relay)
    send(relay, {:start, client, inner, early})
    # What the client sent early comes from the pair, like everything else.
    module.takeover(parent, ref, library, :ranch_tcp, opts, "", state)
  end

  # Erlang has no socketpair. The name exists only until both ends are connected, in a
  # directory that nobody else can enter.
  defp pair(directory) do
    path = Path.join(directory, "relay-" <> Base.url_encode64(:crypto.strong_rand_bytes(6)))
    {:ok, listener} = :gen_tcp.listen(0, [{:ifaddr, {:local, path}}, {:backlog, 1} | @options])

    try do
      {:ok, one} = :gen_tcp.connect({:local, path}, 0, @options, @connect_ms)
      {:ok, other} = :gen_tcp.accept(listener, @connect_ms)
      {one, other}
    after
      :gen_tcp.close(listener)
      File.rm(path)
    end
  end

  # Another descriptor of the same connection. Nothing waits in the old one, because it is
  # passive.
  defp reopen(old) do
    options = %{domain: :local, type: :stream, protocol: :default, dup: true}

    {:ok, socket} =
      case :inet.getfd(old) do
        {:ok, descriptor} -> :socket.open(descriptor, options)
        # It is closed already. One that is not connected fails in the same way.
        {:error, _} -> :socket.open(:local, :stream, :default)
      end

    # One read at a time, so that a fast side cannot fill the memory.
    :ok = :socket.setopt(socket, {:otp, :rcvbuf}, {1, @read_bytes})
    :ok = :gen_tcp.close(old)
    socket
  end

  defp run(connection, info) do
    init(connection, info)
  catch
    # The error itself can hold bytes of the connection. What had passed is not known any
    # more, so there is no closing.
    _, _ ->
      Logger.error("The connection of request #{info.sequence} could not be recorded.")
      Process.exit(connection, :shutdown)
  end

  defp init(connection, info) do
    Process.flag(:trap_exit, true)
    {:ok, _} = Registry.register(info.open, :open, :connection)
    {:ok, _} = Registry.register(info.open, {:connection, info.sequence}, nil)

    state = %{
      info: info,
      connection: connection,
      monitor: Process.monitor(connection),
      reader: Outcomes.follow_reader(info.outcomes),
      sockets: [],
      # The processes that copy from the client and to it.
      copies: %{},
      frames: if(info.websocket, do: %{0 => %Frames{}, 1 => %Frames{}}),
      sizes: %{0 => Body.counter(), 1 => Body.counter()},
      terminal: %Terminal{},
      # The number of the part whose time runs.
      timed: 0,
      ended: nil,
      # Whether the last bytes for the client had a payload, and whether it missed some.
      payload: false,
      lost: false
    }

    :ok = open(state)
    # As in `ExOS.ProviderKit.Recorder`: it is registered before it looks.
    if Registry.meta(info.open, :stopping) == {:ok, true}, do: send(self(), :exos_stop)
    if state.reader == nil, do: send(self(), {:exos_reader, nil})
    send(connection, {self(), :ready})
    loop(state)
  end

  defp open(%{info: info, reader: reader}) do
    fields = %{"event" => "opened", "kind" => Atom.to_string(info.kind)}

    fields =
      if info.request.length > 0,
        do: Map.put(fields, "request", Body.describe(info.request, reader)),
        else: fields

    # If this fails, the store counts it. The backend has already accepted the connection.
    _ = Outcomes.stream(info.outcomes, info.sequence, fields)
    :ok
  end

  defp loop(state) do
    case next(state) do
      {:close, state, reason} -> close(state, reason)
      state -> loop(state)
    end
  end

  defp next(%{monitor: monitor, info: info} = state) do
    receive do
      {:start, client, library, early} ->
        {client, library} = {reopen(client), reopen(library)}

        copies = %{
          copy(client, library, 0, early) => 0,
          copy(library, client, 1, "") => 1
        }

        %{state | sockets: [client, library], copies: copies}

      {:bytes, copy, direction, bytes} ->
        state = record(state, direction, bytes)
        send(copy, :recorded)
        state

      {:part, number} ->
        if state.terminal.number == number, do: end_part(state), else: state

      {:exos_reader, nil} when info.kind != :reports ->
        {:close, %{state | reader: nil}, "reader_key_withdrawn"}

      {:exos_reader, reader} ->
        %{state | reader: reader}

      :exos_stop ->
        {:close, state, "provider_stopped"}

      {{_, :connection}, :exos_stop} ->
        {:close, state, "provider_stopped"}

      {:exos_close, reason} ->
        {:close, state, reason}

      {:EXIT, copy, reason} when is_map_key(state.copies, copy) ->
        {direction, copies} = Map.pop!(state.copies, copy)
        %{state | copies: copies} |> copied(direction, reason) |> finished()

      {:DOWN, ^monitor, _, _, reason} ->
        gone(flush(state), reason)

      :flushed ->
        # If the end of the output has not come through by now, some of it is missing.
        {:close, %{state | lost: state.lost or 1 in Map.values(state.copies)}, nil}
    end
  end

  # The end of a direction was passed on, or the side that was written to is gone.
  defp copied(state, 0, :normal), do: ended_by(state, :client)
  defp copied(state, 1, :normal), do: ended_by(state, :backend)
  # The other direction goes on, because what the side wrote before can still wait.
  defp copied(state, 0, :unwritten), do: state |> flush() |> ended_by(:backend)

  # What was last recorded for the client did not reach it.
  defp copied(state, 1, :unwritten),
    do: %{flush(state) | ended: :client, lost: state.lost or state.payload}

  defp copied(state, _, _), do: %{state | ended: :failed}

  # One side is gone. The other must not keep the rest waiting for ever.
  defp flush(state) do
    Process.send_after(self(), :flushed, state.info.flush_ms)
    state
  end

  defp ended_by(%{ended: nil} = state, side), do: %{state | ended: side}
  defp ended_by(state, _), do: state

  defp finished(%{ended: :failed} = state), do: {:close, state, "failed"}
  defp finished(%{copies: copies} = state) when copies == %{}, do: {:close, state, nil}

  # Nobody takes more from the client, once the library is gone.
  defp finished(%{monitor: nil} = state) do
    if 1 in Map.values(state.copies), do: state, else: {:close, state, nil}
  end

  defp finished(state), do: state

  defp gone(state, reason) do
    if state.sockets != [] and orderly?(reason),
      # What the library wrote before is still passed on.
      do: finished(%{state | monitor: nil}),
      else: {:close, state, "failed"}
  end

  defp orderly?({:shutdown, _}), do: true
  defp orderly?(reason), do: reason in [:normal, :shutdown, :noproc]

  defp ended(%{lost: true}), do: "output_lost"
  defp ended(%{ended: :client}), do: "client_closed"
  defp ended(_), do: "backend_closed"

  defp record(state, direction, bytes) do
    {payload, closed?, state} = payload(state, direction, bytes)
    # Something for the client, so its own end was not the last word.
    state = if direction == 1 and payload != "", do: answered(state), else: state
    state = if direction == 1, do: %{state | payload: payload != "" or begun?(state)}, else: state
    state = if closed?, do: ended_by(state, side(direction)), else: state
    state = update_in(state.sizes[direction], &Body.add(&1, payload))
    if state.info.kind == :terminal, do: keep(state, direction, payload), else: state
  end

  defp payload(%{frames: nil} = state, _, bytes), do: {bytes, false, state}

  defp payload(%{frames: frames} = state, direction, bytes) do
    {payload, closed?, one} = Frames.add(frames[direction], bytes)
    {payload, closed?, %{state | frames: %{frames | direction => one}}}
  end

  defp begun?(%{frames: nil}), do: false
  defp begun?(%{frames: frames}), do: Frames.begun?(frames[1])

  defp answered(%{ended: :client} = state), do: %{state | ended: :backend}
  defp answered(state), do: state

  defp side(0), do: :client
  defp side(1), do: :backend

  defp keep(state, direction, bytes) do
    now = System.system_time(:millisecond)
    {parts, terminal} = Terminal.add(state.terminal, direction, bytes, now)
    state = Enum.reduce(parts, %{state | terminal: terminal}, &store(&2, &1))
    number = state.terminal.number

    if state.terminal.part && state.timed != number do
      Process.send_after(self(), {:part, number}, state.info.part_ms)
      %{state | timed: number}
    else
      state
    end
  end

  defp end_part(state) do
    case Terminal.flush(state.terminal) do
      {nil, _} -> state
      {part, terminal} -> store(%{state | terminal: terminal}, part)
    end
  end

  # A part that is lost keeps its number, so that the journal shows the hole.
  defp store(%{info: info} = state, part) do
    with %{} = reader <- state.reader,
         {:ok, content} <- Seal.content(reader, part.bytes) do
      part_body = %{"length" => byte_size(part.bytes), "content" => content}
      fields = %{"event" => "content", "number" => part.number, "part" => part_body}

      if Outcomes.stream(info.outcomes, info.sequence, fields) == :ok,
        do: state,
        else: lose(state, part, "not_stored")
    else
      _ -> lose(state, part, "reader_key_unavailable")
    end
  end

  defp lose(state, part, reason) do
    terminal =
      Enum.reduce(part.counts, state.terminal, fn {direction, size}, terminal ->
        Terminal.leave_out(terminal, direction, reason, size)
      end)

    %{state | terminal: terminal}
  end

  # First the connection, because storing can take its time.
  defp close(%{info: info} = state, reason) do
    reason = reason || ended(state)
    for {copy, _} <- state.copies, do: Process.exit(copy, :kill)
    # This does not wait for a client that does not read.
    for socket <- state.sockets, do: :socket.close(socket)
    # One that ended by itself leaves the library to finish.
    unless reason in @ended, do: Process.exit(state.connection, :shutdown)

    state = end_part(state)
    sizes = for direction <- [0, 1], into: %{}, do: {@names[direction], size(state, direction)}
    fields = Map.merge(sizes, %{"event" => "closed", "reason" => reason})
    Outcomes.stream(info.outcomes, info.sequence, fields)
  end

  defp size(%{info: %{kind: :terminal}} = state, direction) do
    size = %{"length" => state.sizes[direction].length}
    left_out = state.terminal.left_out[direction]
    if left_out == %{}, do: size, else: Map.put(size, "left_out", left_out)
  end

  defp size(state, direction), do: Body.size(state.sizes[direction])

  defp copy(from, to, direction, early) do
    relay = self()

    spawn_link(fn ->
      if early != "", do: pass(relay, to, direction, early)
      copy_all(relay, from, to, direction)
    end)
  end

  # Ends normally at the end of the input, which is passed on.
  defp copy_all(relay, from, to, direction) do
    case :socket.recv(from, 0, [], :infinity) do
      {:ok, bytes} ->
        pass(relay, to, direction, bytes)
        copy_all(relay, from, to, direction)

      {:error, _} ->
        :socket.shutdown(to, :write)
    end
  end

  # Recorded first: nothing reaches either side without being counted, and what answers it
  # comes after it.
  defp pass(relay, to, direction, bytes) do
    send(relay, {:bytes, self(), direction, bytes})
    receive do: (:recorded -> :ok)
    if :socket.send(to, bytes) != :ok, do: exit(:unwritten)
  end
end
