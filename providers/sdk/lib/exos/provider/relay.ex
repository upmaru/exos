defmodule ExOS.Provider.Relay do
  @moduledoc """
  Stands between the client and the workload library on an upgraded connection.

  Cowboy hands the connection to a protocol module of the library and forgets it. With this
  module in front, the library gets one end of a local socket pair instead, and the bytes
  are copied between its other end and the client. So the SDK sees both directions of every
  kind of upgrade, and the library stays as it is.

  Each direction has a process that reads, then writes, and only then reads again, so a slow
  side slows the other one down and nothing piles up here. The end of one direction is passed
  on as such, and the other goes on. The connection ends when both have ended, when a side
  cannot be written, or when the library's process ends.
  """

  @connect_ms 5_000
  @options [:binary, active: false, exit_on_close: false, packet: :raw]

  @doc "Cowboy calls this in the connection's process, in place of `module`."
  @spec takeover(pid(), term(), term(), module(), map(), binary(), {module(), term(), map()}) ::
          no_return()
  def takeover(parent, ref, client, transport, opts, buffer, {module, state, info}) do
    {:ok, inner, library} = pair(info.directory)
    :ok = transport.setopts(client, active: false, exit_on_close: false)
    connection = self()

    relay =
      spawn(fn ->
        receive do: (:start -> run(connection, {client, transport}, {inner, :ranch_tcp}, buffer))
      end)

    :ok = transport.controlling_process(client, relay)
    :ok = :gen_tcp.controlling_process(inner, relay)
    send(relay, :start)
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
      {:ok, one, other}
    after
      :gen_tcp.close(listener)
      File.rm(path)
    end
  end

  defp run(connection, client, library, early) do
    Process.flag(:trap_exit, true)
    monitor = Process.monitor(connection)
    received = spawn_link(fn -> copy(client, library, early) end)
    sent = spawn_link(fn -> copy(library, client, "") end)
    await(%{monitor: monitor, received: received, sent: sent})
    for {socket, transport} <- [client, library], do: transport.close(socket)
  end

  defp await(%{received: nil, sent: nil}), do: :ok

  defp await(%{monitor: monitor, received: received, sent: sent} = state) do
    receive do
      {:EXIT, ^received, :normal} -> await(%{state | received: nil})
      {:EXIT, ^sent, :normal} -> await(%{state | sent: nil})
      {:EXIT, _, _} -> :ok
      # The library is gone. What it wrote before is still passed on.
      {:DOWN, ^monitor, _, _, _} when sent == nil -> :ok
      {:DOWN, ^monitor, _, _, _} -> receive do: ({:EXIT, ^sent, _} -> :ok)
    end
  end

  # Ends normally at the end of the input, which is passed on.
  defp copy({_, _} = from, {socket, transport} = to, bytes) do
    if bytes != "" and transport.send(socket, bytes) != :ok, do: exit(:closed)

    case elem(from, 1).recv(elem(from, 0), 0, :infinity) do
      {:ok, bytes} -> copy(from, to, bytes)
      {:error, :closed} -> transport.shutdown(socket, :write)
      {:error, _} -> exit(:closed)
    end
  end
end
