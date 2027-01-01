defmodule ExOS.ProviderKit.RelayTest do
  @moduledoc """
  Task 2.9 of `add-routed-workload-providers`: what is recorded of an upgraded connection. The
  test is the router, the client, the workload library with its backend, and ExOS, over real
  Unix sockets. The libraries themselves are in `ExOS.ProviderKit.ListenerQualificationTest`.
  """
  use ExUnit.Case, async: true
  import ExOS.ProviderKit.Fixture
  import ExOS.ProviderKit.UploadFixture, only: [inline: 2, key: 0, wire: 3]
  import ExUnit.CaptureLog
  alias ExOS.ProviderKit.{Body, Bundle, Frames, Listener, Outcomes, Relay, Routed, Server}
  alias ExOS.ProviderKit.Terminal
  alias ExOS.SealReader

  @kept 65_536
  @mib 1_048_576

  defmodule Library do
    @moduledoc "Upgrades everything, and hands its end of the connection to the test."
    def init(req, test) do
      path = :cowboy_req.path(req)
      send(test, {:called, path})
      if path =~ "terminal", do: :ok = Routed.terminal(req)

      if path =~ "waits" do
        send(test, {:waits, self()})
        receive do: (:go -> :ok)
      end

      send(test, {:offer, :cowboy_req.header("sec-websocket-extensions", req)})
      upgrade = :cowboy_req.header("upgrade", req, "none")
      headers = %{"connection" => "Upgrade", "upgrade" => upgrade}
      :cowboy_req.cast({:switch_protocol, headers, __MODULE__, test}, req)
      {:ok, req, test}
    end

    def takeover(_, _, socket, transport, _, "", test) do
      :ok = transport.controlling_process(socket, test)
      send(test, {:library, self(), socket})
      receive do: ({:end, reason} -> exit(reason))
    end
  end

  setup_all do
    {public, private} = SealReader.keypair()
    Map.merge(key(), %{reader: public, opener: private})
  end

  defp start(context, opts \\ []) do
    defaults = [
      routed: {Library, self()},
      reports_only: &(&1.path == "/events"),
      bundle: Bundle.routed(provider: "test-provider", version: "1.2.3"),
      handler: nil
    ]

    provider = provider([], Keyword.merge(defaults, opts))
    context = context |> Map.merge(provider) |> Map.put(:observer, observe(provider.socket))
    {%{"type" => "start"}, context} = record(context)
    put_reader(context, context.observer, context.reader)
    context
  end

  defp record(context) do
    {record, observer} = acknowledge_frame(context.observer)
    {record, %{context | observer: observer}}
  end

  # An open connection. `library` is the end that the library got.
  defp connect_to(context, path, sequence, headers \\ []) do
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, upgrade_head(path, sequence, headers))
    assert {"HTTP/1.1 101" <> _, ""} = read_head(client)
    Map.merge(taken(), %{client: client, sequence: sequence})
  end

  defp taken do
    assert_receive {:library, pid, library}, 5_000
    %{pid: pid, library: library}
  end

  defp upgrade_head(path, sequence, headers) do
    upgrade = [{"connection", "Upgrade"}, {"upgrade", "tcp"}]
    upgrade = Enum.reject(upgrade, fn {name, _} -> List.keymember?(headers, name, 0) end)
    head("GET", path, [{"exos-journal-sequence", "#{sequence}"} | upgrade] ++ headers)
  end

  # What one side writes, the other gets. So it is also recorded by then.
  defp type(connection, bytes), do: pass(connection.client, connection.library, bytes)
  defp print(connection, bytes), do: pass(connection.library, connection.client, bytes)

  defp pass(from, to, bytes) do
    writer = Task.async(fn -> :gen_tcp.send(from, bytes) end)
    assert read(to, "", byte_size(bytes)) == bytes
    assert Task.await(writer) == :ok
  end

  # The library and then the client close.
  defp finish(connection) do
    :gen_tcp.close(connection.library)
    send(connection.pid, {:end, :normal})
    assert read_to_end(connection.client) == ""
    :gen_tcp.close(connection.client)
  end

  # The provider has forgotten the opening by then, so it is in no later look at the store.
  defp opened(context, sequence, kind) do
    {%{"id" => id} = record, context} = record(context)
    assert %{"event" => "opened", "sequence" => ^sequence, "kind" => ^kind} = record
    eventually(fn -> Enum.all?(Outcomes.pending(outcomes(context)), &(&1["id"] > id)) end)
    {record, context}
  end

  defp closed(context, sequence) do
    {record, context} = record(context)
    assert %{"event" => "closed", "sequence" => ^sequence} = record
    {record, context}
  end

  # The pieces of the next record, which is a part.
  defp part(context, sequence, number, opener \\ nil) do
    {record, context} = record(context)
    assert %{"event" => "content", "sequence" => ^sequence, "number" => ^number} = record
    {pieces(opener || context.opener, record["part"]), context}
  end

  defp pieces(opener, body), do: opener |> open(body) |> pieces()
  defp pieces(""), do: []

  defp pieces(<<direction, at::64, size::32, bytes::binary-size(size), rest::binary>>) do
    assert abs(System.system_time(:millisecond) - at) < 60_000
    [{direction, bytes} | pieces(rest)]
  end

  defp open(opener, %{"length" => length, "content" => %{"id" => id, "sealed" => sealed}}) do
    opened = SealReader.open(opener, "journal/host-1/#{id}", sealed)
    assert byte_size(opened) == length
    opened
  end

  defp outcomes(context), do: Server.outcomes(context.name)
  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp change(context, sql) do
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(context.directory, "outcomes.sqlite3"))
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
  end

  describe "a transfer" do
    test "leaves its sizes, with digests above 64 KiB", context do
      context = start(context)
      connection = connect_to(context, "/sftp", 1)
      {opened, context} = opened(context, 1, "transfer")
      assert Map.keys(opened) == ~w(at event id kind sequence type)

      short = :crypto.strong_rand_bytes(@kept)
      long = :crypto.strong_rand_bytes(@kept + 1)
      type(connection, short)
      print(connection, long)
      finish(connection)

      {closed, _} = closed(context, 1)
      assert closed["received"] == %{"length" => @kept}
      assert closed["sent"] == %{"length" => @kept + 1, "sha256" => sha256(long)}
      assert Map.keys(closed) == ~w(at event id reason received sent sequence type)
    end

    test "has the sealed body of its request in the opening", context do
      context = start(context)
      body = ~s({"Tty":false})
      client = connect(context.socket)

      headers = [
        {"connection", "Upgrade"},
        {"upgrade", "tcp"},
        {"exos-journal-sequence", "1"}
      ]

      request = [path: "/exec", headers: headers] ++ inline(context, body)
      :ok = :gen_tcp.send(client, wire(context, body, request))
      assert {"HTTP/1.1 101" <> _, ""} = read_head(client)
      connection = Map.put(taken(), :client, client)
      {opened, context} = opened(context, 1, "transfer")
      assert open(context.opener, opened["request"]) == body
      finish(connection)
      assert {%{"received" => %{"length" => 0}}, _} = closed(context, 1)
    end

    # The connection may stay open for days.
    test "does not keep the room of the upload that its request had", context do
      context = start(context, streamed_bodies: 300_000)
      body = :crypto.strong_rand_bytes(200_000)
      {client, last} = upload(context, "/exec", 1, body)
      :ok = :gen_tcp.send(client, last)
      assert {"HTTP/1.1 101" <> _, ""} = read_head(client)
      connection = Map.put(taken(), :client, client)
      assert staged(context) == 0

      {opened, context} = opened(context, 1, "transfer")
      assert opened["request"] == %{"length" => 200_000, "sha256" => sha256(body)}
      type(connection, "input")
      print(connection, "output")
      finish(connection)
      {closed, _} = closed(context, 1)
      # Nothing of the upload or its record counts as input of the connection.
      assert closed["received"] == %{"length" => 5}
      assert closed["sent"] == %{"length" => 6}
    end
  end

  # An upload that asks for an upgrade and is on the disk, and its last byte.
  defp upload(context, path, sequence, body) do
    headers = [
      {"connection", "Upgrade"},
      {"upgrade", "tcp"},
      {"exos-journal-sequence", "#{sequence}"}
    ]

    wire = context |> wire(body, path: path, headers: headers) |> IO.iodata_to_binary()
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - 1))
    eventually(fn -> staged(context) > @kept end)
    {client, binary_part(wire, byte_size(wire), -1)}
  end

  # What all uploads together have on the disk.
  defp staged(context) do
    options = :ranch.get_protocol_options(Module.concat(context.name, Listener))
    :atomics.get(options.cowboy.exos_uploads.staged, 1)
  end

  describe "the closing says" do
    setup context do
      context = start(context)
      connection = connect_to(context, "/exec", 1)
      {_, context} = opened(context, 1, "transfer")
      {:ok, context: context, connection: connection}
    end

    test "client_closed if nothing came for the client after it ended", context do
      %{client: client, library: library, pid: pid} = context.connection
      type(context.connection, "input")
      print(context.connection, "output")
      :ok = :gen_tcp.shutdown(client, :write)
      assert read_to_end(library) == ""
      :gen_tcp.close(library)
      send(pid, {:end, :normal})
      assert {%{"reason" => "client_closed"}, _} = closed(context.context, 1)
    end

    # `echo x | docker run -i`
    test "backend_closed if something came", context do
      %{client: client, library: library} = context.connection
      type(context.connection, "input")
      :ok = :gen_tcp.shutdown(client, :write)
      assert read_to_end(library) == ""
      print(context.connection, "output")
      finish(context.connection)
      assert {%{"reason" => "backend_closed"}, _} = closed(context.context, 1)
    end

    # Erlang has already closed the socket, for example because the 101 could not be written.
    test "client_closed if the client was gone before the relay began", context do
      name = context.context.name
      client = connect(context.context.socket)
      :gen_tcp.close(client)

      info = %{
        outcomes: Server.outcomes(name),
        open: Module.concat(name, Open),
        id: make_ref(),
        sequence: 2,
        kind: :transfer,
        request: Body.counter(),
        websocket: false,
        directory: context.context.directory,
        part_ms: 60_000,
        flush_ms: 30_000
      }

      test = self()

      spawn(fn ->
        Relay.takeover(test, nil, client, :ranch_tcp, %{}, "", {Library, test, info})
      end)

      %{library: library} = taken()
      {_, context} = opened(context.context, 2, "transfer")
      assert read_to_end(library) == ""
      :gen_tcp.close(library)
      assert {%{"reason" => "client_closed"}, _} = closed(context, 2)
    end

    test "output_lost if the client was gone before it had everything", context do
      %{client: client, library: library} = context.connection
      :gen_tcp.close(client)
      assert read_to_end(library) == ""
      :ok = :gen_tcp.send(library, "output")
      assert read_to_end(library) == ""
      assert {%{"reason" => "output_lost"}, _} = closed(context.context, 1)
    end

    test "backend_closed if the library is gone, with all that it wrote", context do
      %{client: client, library: library, pid: pid} = context.connection
      output = :crypto.strong_rand_bytes(300_000)
      # Input that nobody takes any more must not cost the rest of the output.
      :ok = :gen_tcp.send(client, "input")
      reader = Task.async(fn -> read_to_end(client) end)
      :ok = :gen_tcp.send(library, output)
      _ = :gen_tcp.send(client, "more input")
      :gen_tcp.close(library)
      send(pid, {:end, :normal})
      assert Task.await(reader) == output
      {closed, _} = closed(context.context, 1)
      assert closed["reason"] == "backend_closed"
      assert closed["sent"] == %{"length" => 300_000, "sha256" => sha256(output)}
    end

    @tag :capture_log
    test "failed if the library crashed", context do
      send(context.connection.pid, {:end, :crash})
      assert read_to_end(context.connection.client) == ""
      assert {%{"reason" => "failed"}, _} = closed(context.context, 1)
    end

    test "the reason that the provider gives", context do
      %{client: client, library: library, pid: pid} = context.connection
      name = context.context.name
      monitor = Process.monitor(pid)
      :ok = Server.close(name, 2, "not_this_one")
      type(context.connection, "still open")
      :ok = Server.close(name, 1, "certificate_revoked")
      assert read_to_end(client) == ""
      assert read_to_end(library) == ""
      assert_receive {:DOWN, ^monitor, _, _, _}, 5_000
      assert {%{"reason" => "certificate_revoked"}, _} = closed(context.context, 1)
      assert_raise ArgumentError, fn -> Server.close(name, 1, "Not a reason") end
    end
  end

  # A write to a side that is gone fails, while the last bytes of that side still wait. The
  # tests hold the relay's processes, so that it always comes to this order.
  describe "what a side wrote before it closed" do
    # Without the tag, the listener's own limit applies.
    setup context,
      do: {:ok, context: start(context, context |> Map.take([:flush_ms]) |> Map.to_list())}

    for {path, kind} <- [{"/terminal", "terminal"}, {"/exec", "transfer"}, {"/events", "reports"}] do
      test "reaches the client, although it types something more, on #{path}", context do
        context = context.context
        connection = connect_to(context, unquote(path), 1)
        %{client: client, library: library, pid: pid} = connection
        {_, context} = opened(context, 1, unquote(kind))
        output = :crypto.strong_rand_bytes(300_000)
        print(connection, output)

        relay = relay(context, 1)
        {to_client, last} = close_with_waiting(relay, library, 1)
        send(pid, {:end, :normal})
        :ok = :gen_tcp.send(client, "typed too late")
        let_fail(relay, 0)
        :erlang.resume_process(to_client)

        assert read_to_end(client) == last
        # A terminal has its parts first.
        closed = context |> until(&(&1["event"] == "closed")) |> List.last()
        assert closed["reason"] == "backend_closed"
        assert closed["sent"]["length"] == 300_000 + byte_size(last)

        if unquote(kind) != "terminal",
          do: assert(closed["sent"]["sha256"] == sha256(output <> last))
      end
    end

    test "reaches the library, although it has something more for the client", context do
      context = context.context
      connection = connect_to(context, "/exec", 1)
      %{client: client, library: library} = connection
      {_, context} = opened(context, 1, "transfer")
      # So the relay copies already.
      type(connection, "input")

      relay = relay(context, 1)
      {to_library, last} = close_with_waiting(relay, client, 0)
      :ok = :gen_tcp.send(library, "output")
      let_fail(relay, 1)
      :erlang.resume_process(to_library)

      assert read_to_end(library) == last
      {closed, _} = closed(context, 1)
      assert closed["received"]["length"] == byte_size("input" <> last)
      assert closed["received"]["sha256"] == sha256("input" <> last)
      # The output did not reach the client, and the closing does not hide it.
      assert closed["reason"] == "output_lost"
      # The library may finish what it got.
      monitor = Process.monitor(connection.pid)
      send(connection.pid, {:end, :normal})
      assert_receive {:DOWN, ^monitor, _, _, :normal}, 5_000
    end

    @tag flush_ms: 50
    test "does not keep the connection open for a client that never reads", context do
      context = context.context
      connection = connect_to(context, "/exec", 1)
      {_, context} = opened(context, 1, "transfer")
      # The client's side is full long before this has passed.
      :ok = :gen_tcp.send(connection.library, String.duplicate("x", 20 * @mib))
      send(connection.pid, {:end, :normal})
      assert {%{"reason" => "output_lost"}, _} = closed(context, 1)
      assert byte_size(read_to_end(connection.client)) < 20 * @mib
    end

    # The library's process stays, so only the failed write says that nobody is there.
    @tag flush_ms: 50
    test "does not keep it open after a failed write either", context do
      context = context.context
      connection = connect_to(context, "/exec", 1)
      {_, context} = opened(context, 1, "transfer")
      print(connection, "output")
      relay = relay(context, 1)
      # Never let go again, like one whose client does not read.
      {_, _} = close_with_waiting(relay, connection.library, 1)
      :ok = :gen_tcp.send(connection.client, "typed too late")
      let_fail(relay, 0)
      assert {%{"reason" => "output_lost"}, _} = closed(context, 1)
      assert read_to_end(connection.client) == ""
    end

    @tag flush_ms: 50
    test "does not keep it open for a library that never reads", context do
      context = context.context
      connection = connect_to(context, "/exec", 1)
      {_, context} = opened(context, 1, "transfer")
      type(connection, "input")
      relay = relay(context, 1)
      # Never let go again, like one whose library does not read.
      {_, _} = close_with_waiting(relay, connection.client, 0)
      :ok = :gen_tcp.send(connection.library, "output")
      let_fail(relay, 1)
      assert {%{"reason" => "output_lost"}, _} = closed(context, 1)
      assert read_to_end(connection.library) == ""
    end

    test "is not missed by a client that only did not get a WebSocket's goodbye", context do
      context = context.context
      headers = [{"upgrade", "websocket"}]

      for {bytes, sequence, reason} <- [
            {unmasked(0x88, <<1000::16>>), 1, "client_closed"},
            {unmasked(0x82, "file"), 2, "output_lost"},
            # Only the header of a message, whose payload is still to come.
            {<<0x82, 4>>, 3, "output_lost"},
            {<<0x82>>, 4, "output_lost"}
          ],
          reduce: context do
        context ->
          connection = connect_to(context, "/ws", sequence, headers)
          {_, context} = opened(context, sequence, "transfer")
          :gen_tcp.close(connection.client)
          assert read_to_end(connection.library) == ""
          :ok = :gen_tcp.send(connection.library, bytes)
          assert {%{"reason" => ^reason}, context} = closed(context, sequence)
          context
      end
    end
  end

  # Writes 100,005 bytes and closes `socket`, while the relay has read only the first 5 of
  # them. Returns the process that has the others before it, held, and all the bytes.
  defp close_with_waiting(relay, socket, direction) do
    :erlang.suspend_process(relay)
    :ok = :inet.setopts(socket, sndbuf: 200_000)
    first = "first"
    :ok = :gen_tcp.send(socket, first)
    copy = copying(relay, direction)
    :erlang.suspend_process(copy)
    rest = :crypto.strong_rand_bytes(100_000)
    # This returns when the relay's end has all of them.
    :ok = :gen_tcp.send(socket, rest)
    :ok = :gen_tcp.close(socket)
    {copy, first <> rest}
  end

  # Lets the relay go on until the bytes of `direction` could not be written.
  defp let_fail(relay, direction) do
    monitor = Process.monitor(copying(relay, direction))
    :erlang.resume_process(relay)
    assert_receive {:DOWN, ^monitor, _, _, _}, 5_000
  end

  # The process that waits until the held relay has recorded its bytes.
  defp copying(relay, direction) do
    found = fn ->
      {:messages, messages} = Process.info(relay, :messages)
      Enum.find_value(messages, fn m -> match?({:bytes, _, ^direction, _}, m) && elem(m, 1) end)
    end

    eventually(fn -> found.() != nil end)
    found.()
  end

  describe "a WebSocket" do
    @upgrade [{"upgrade", "WebSocket"}, {"sec-websocket-extensions", "permessage-deflate"}]

    test "is recorded by the payload of its text and binary messages", context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1, @upgrade)
      # Compressed messages could not be recorded, so the backend does not see the offer.
      assert_received {:offer, :undefined}
      {_, context} = opened(context, 1, "terminal")

      type(connection, IO.iodata_to_binary(masked(0x82, "ls")))
      resize = ~s({"command":"window-resize"})
      type(connection, IO.iodata_to_binary(masked(0x81, resize)))
      type(connection, IO.iodata_to_binary(masked(0x89, "ping")))
      print(connection, IO.iodata_to_binary(unmasked(0x8A, "ping")))
      print(connection, IO.iodata_to_binary(unmasked(0x82, "file")))
      type(connection, IO.iodata_to_binary(masked(0x88, <<1000::16>>)))
      print(connection, IO.iodata_to_binary(unmasked(0x88, <<1000::16>>)))
      finish(connection)

      {pieces, context} = part(context, 1, 1)
      assert joined(pieces, 0) == "ls" <> resize
      assert joined(pieces, 1) == "file"
      {closed, _} = closed(context, 1)
      assert closed["received"] == %{"length" => byte_size("ls" <> resize)}
      assert closed["sent"] == %{"length" => 4}
      # The library closed the socket, but the client had said goodbye.
      assert closed["reason"] == "client_closed"
    end

    test "gives its payload however its frames are cut" do
      messages = [{0x02, "ab"}, {0x89, "ping"}, {0x80, String.duplicate("c", 300)}, {0x81, ""}]
      messages = messages ++ [{0x82, :crypto.strong_rand_bytes(70_000)}, {0x88, "bye"}]
      payload = for {first, bytes} <- messages, first not in [0x89, 0x88], into: "", do: bytes

      for frame <- [&masked/2, &unmasked/2], size <- [1, 2, 3, 7, 1_000, 100_000] do
        wire =
          for {first, bytes} <- messages, into: "", do: IO.iodata_to_binary(frame.(first, bytes))

        {found, closed, _} =
          Enum.reduce(cut(wire, size), {"", 0, %Frames{}}, fn bytes, {found, closed, frames} ->
            {more, closed?, frames} = Frames.add(frames, bytes)
            {found <> more, if(closed?, do: closed + 1, else: closed), frames}
          end)

        assert found == payload
        assert closed == 1
      end
    end
  end

  defp joined(pieces, direction), do: for({^direction, bytes} <- pieces, into: "", do: bytes)
  defp cut("", _), do: []

  defp cut(bytes, size) do
    size = min(size, byte_size(bytes))
    <<part::binary-size(^size), rest::binary>> = bytes
    [part | cut(rest, size)]
  end

  describe "a terminal" do
    test "is sealed in parts that hold both directions in their order", context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1)
      {_, context} = opened(context, 1, "terminal")
      type(connection, "whoami\n")
      print(connection, "root\n")
      type(connection, "exit\n")
      finish(connection)

      {pieces, context} = part(context, 1, 1)
      assert pieces == [{0, "whoami\n"}, {1, "root\n"}, {0, "exit\n"}]
      {closed, _} = closed(context, 1)
      # Not even the size has a digest.
      assert {closed["received"], closed["sent"]} == {%{"length" => 12}, %{"length" => 5}}
    end

    test "has a part once its time is over, and none while it is quiet", context do
      context = start(context, part_ms: 20)
      connection = connect_to(context, "/terminal", 1)
      {_, context} = opened(context, 1, "terminal")

      context =
        for number <- 1..3, reduce: context do
          context ->
            print(connection, "line #{number}")
            {pieces, context} = part(context, 1, number)
            assert pieces == [{1, "line #{number}"}]
            context
        end

      assert silent?(context.observer)
      finish(connection)
      assert {%{"sent" => %{"length" => 18}}, _} = closed(context, 1)
    end

    test "has no part that ends early, because the one before it was full", context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1)
      {_, context} = opened(context, 1, "terminal")
      print(connection, String.duplicate("x", @kept))
      {_, context} = part(context, 1, 1)
      # The time of the first part is over.
      send(relay(context, 1), {:part, 1})
      type(connection, "typed")
      finish(connection)
      {pieces, context} = part(context, 1, 2)
      assert {joined(pieces, 1), joined(pieces, 0)} == {String.duplicate("x", 13), "typed"}
      assert {%{"event" => "closed"}, _} = closed(context, 1)
    end

    test "keeps the start of a flood, and what is typed after it", context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1)
      {_, context} = opened(context, 1, "terminal")
      flood = :crypto.strong_rand_bytes(5 * @mib)
      print(connection, flood)
      type(connection, "rm -rf /\n")
      print(connection, "more")
      finish(connection)

      {pieces, closed} = until_closed(context, 1)
      kept = joined(pieces, 1)
      assert byte_size(kept) in (@mib - 60_000)..@mib
      assert String.starts_with?(flood, kept)
      assert joined(pieces, 0) == "rm -rf /\n"
      size = 5 * @mib + 4
      left_out = %{"over_limit" => size - byte_size(kept)}
      assert closed["sent"] == %{"length" => size, "left_out" => left_out}
      assert closed["received"] == %{"length" => 9}
    end

    test "keeps the start of a paste, not what is typed after it, and all output", context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1)
      {_, context} = opened(context, 1, "terminal")
      paste = :crypto.strong_rand_bytes(2 * @mib)
      type(connection, paste)
      type(connection, "rm -rf /\n")
      output = :crypto.strong_rand_bytes(500_000)
      print(connection, output)
      finish(connection)

      {pieces, closed} = until_closed(context, 1)
      kept = joined(pieces, 0)
      assert byte_size(kept) < @mib
      assert String.starts_with?(paste, kept)
      assert joined(pieces, 1) == output
      size = 2 * @mib + 9
      left_out = %{"over_limit" => size - byte_size(kept)}
      assert closed["received"] == %{"length" => size, "left_out" => left_out}
      assert closed["sent"] == %{"length" => 500_000}
    end
  end

  # All pieces up to the closing. The parts are numbered without a hole.
  defp until_closed(context, sequence, number \\ 1, found \\ []) do
    case record(context) do
      {%{"event" => "content", "sequence" => ^sequence, "number" => ^number} = record, context} ->
        assert record["part"]["length"] <= @kept
        pieces = pieces(context.opener, record["part"])
        until_closed(context, sequence, number + 1, found ++ pieces)

      {%{"event" => "closed", "sequence" => ^sequence} = closed, _} ->
        {found, closed}
    end
  end

  describe "the limit of a direction" do
    # 1 MiB, 2 KiB for each part and 13 bytes for each piece.
    test "is 1 MiB with what each part and piece costs" do
      {parts, terminal} = Terminal.add(%Terminal{}, 1, String.duplicate("x", 2 * @mib), 0)
      {last, terminal} = Terminal.flush(terminal)
      parts = parts ++ [last]
      kept = @mib - length(parts) * (2_048 + 13)
      assert parts |> Enum.map(& &1.counts[1]) |> Enum.sum() == kept
      assert terminal.left_out == %{0 => %{}, 1 => %{"over_limit" => 2 * @mib - kept}}
      assert Enum.all?(Enum.drop(parts, -1), &(byte_size(&1.bytes) == @kept))
      assert Enum.map(parts, & &1.number) == Enum.to_list(1..length(parts))
    end

    test "is exact on both sides" do
      # One part with one piece at a time, until 100 bytes are left.
      kept = @mib - 2_048 - 13 - 100
      fill = &fill(%Terminal{}, 0, &1)
      room = fn terminal -> @mib - terminal.used[0] end

      terminal = fill.(kept)
      left = room.(terminal)
      assert left >= 2_048 + 13 + 1
      fits = left - 2_048 - 13

      {[], full} = Terminal.add(terminal, 0, String.duplicate("y", fits), 0)
      assert {full.left_out[0], full.part.counts} == {%{}, %{0 => fits}}
      {[], over} = Terminal.add(terminal, 0, String.duplicate("y", fits + 1), 0)
      assert {over.left_out[0], over.part.counts} == {%{"over_limit" => 1}, %{0 => fits}}
      # From then on nothing more of this direction, so there is no hole in what is kept.
      {[], over} = Terminal.add(over, 0, "z", 0)
      assert {over.left_out[0], over.part.counts} == {%{"over_limit" => 2}, %{0 => fits}}
      {[], over} = Terminal.add(over, 1, "output", 0)
      assert over.part.counts == %{0 => fits, 1 => 6}
    end

    test "counts 2 KiB for each part, so that a quiet terminal has at most 508" do
      {parts, terminal} =
        Enum.reduce(1..600, {0, %Terminal{}}, fn minute, {parts, terminal} ->
          {[], terminal} = Terminal.add(terminal, 1, "1", minute * 60_000)
          {part, terminal} = Terminal.flush(terminal)
          {if(part, do: parts + 1, else: parts), terminal}
        end)

      assert parts == div(@mib, 2_048 + 13 + 1)
      assert terminal.left_out[1] == %{"over_limit" => 600 - parts}
    end

    test "counts 2 KiB for each direction in a part" do
      {[], terminal} = Terminal.add(%Terminal{}, 0, "in", 0)
      {[], terminal} = Terminal.add(terminal, 1, "out", 0)
      {[], terminal} = Terminal.add(terminal, 0, "in", 0)
      assert terminal.used == %{0 => 2_048 + 2 * 15, 1 => 2_048 + 16}
    end
  end

  # Full parts, until `size` bytes are used at most.
  defp fill(terminal, direction, size) do
    if terminal.used[direction] + @kept + 2_048 > size do
      terminal
    else
      bytes = String.duplicate("x", @kept - 13)
      {[], terminal} = Terminal.add(terminal, direction, bytes, 0)
      {%{bytes: full}, terminal} = Terminal.flush(terminal)
      assert byte_size(full) == @kept
      fill(terminal, direction, size)
    end
  end

  test "bytes within a second are one piece" do
    add = fn terminal, direction, bytes, now ->
      {[], terminal} = Terminal.add(terminal, direction, bytes, now)
      terminal
    end

    terminal =
      %Terminal{}
      |> add.(0, "a", 5_000)
      |> add.(0, "b", 5_999)
      |> add.(0, "c", 6_000)
      |> add.(1, "d", 6_001)
      |> add.(0, "e", 6_002)
      # The clock was set back.
      |> add.(0, "f", 1_000)

    {part, _} = Terminal.flush(terminal)

    piece = fn direction, at, bytes ->
      <<direction, at::64, byte_size(bytes)::32, bytes::binary>>
    end

    assert part.bytes ==
             piece.(0, 5_000, "ab") <>
               piece.(0, 6_000, "c") <>
               piece.(1, 6_001, "d") <> piece.(0, 6_002, "e") <> piece.(0, 1_000, "f")
  end

  test "a size has a digest only above 64 KiB, and keeps no byte" do
    body = Body.add(Body.counter(), String.duplicate("x", @kept))
    assert Body.size(body) == %{"length" => @kept}
    assert body.bytes == nil
    long = String.duplicate("x", @kept + 1)
    assert Body.size(Body.add(body, "x")) == %{"length" => @kept + 1, "sha256" => sha256(long)}
  end

  describe "without a reader key" do
    test "every upgrade but one that only reports is refused", context do
      context = start(context)
      put_reader(context, context.observer, nil)

      for path <- ["/terminal", "/sftp", "/nobody/knows"] do
        client = connect(context.socket)
        :ok = :gen_tcp.send(client, upgrade_head(path, 1, []))
        answer = read_to_end(client)
        assert answer =~ "HTTP/1.1 503"
        assert answer =~ "reader_key_unavailable"
      end

      refute_received {:called, _}

      context =
        for _ <- 1..3, reduce: context do
          context ->
            assert {%{"type" => "outcome", "status" => 503}, context} = record(context)
            context
        end

      connection = connect_to(context, "/events", 4)
      {_, context} = opened(context, 4, "reports")
      print(connection, "event")
      finish(connection)
      assert {%{"sent" => %{"length" => 5}}, _} = closed(context, 4)
    end

    # The provider was wrong about the route.
    test "a terminal is closed, although its route was said to report only", context do
      context = start(context, reports_only: fn _ -> true end)
      put_reader(context, context.observer, nil)
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, upgrade_head("/terminal", 1, []))
      assert "HTTP/1.1 101" <> _ = read_to_end(client)
      {_, context} = opened(context, 1, "terminal")
      assert {%{"reason" => "reader_key_withdrawn"}, _} = closed(context, 1)
    end
  end

  test "a withdrawn reader key closes what is open, and counts what is not sealed", context do
    context = start(context)
    terminal = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")
    transfer = connect_to(context, "/sftp", 2)
    {_, context} = opened(context, 2, "transfer")
    events = connect_to(context, "/events", 3)
    {_, context} = opened(context, 3, "reports")
    type(terminal, "secret")
    print(terminal, "output")
    type(transfer, "bytes")

    put_reader(context, context.observer, nil)

    for connection <- [terminal, transfer] do
      assert read_to_end(connection.client) == ""
      assert read_to_end(connection.library) == ""
    end

    {one, context} = record(context)
    {two, context} = record(context)
    [one, two] = Enum.sort_by([one, two], & &1["sequence"])
    assert {one["reason"], two["reason"]} == {"reader_key_withdrawn", "reader_key_withdrawn"}
    left_out = %{"reader_key_unavailable" => 6}
    assert one["received"] == %{"length" => 6, "left_out" => left_out}
    assert one["sent"] == %{"length" => 6, "left_out" => left_out}
    assert two["received"] == %{"length" => 5}

    print(events, "still open")
    finish(events)
    assert {%{"reason" => "backend_closed"}, _} = closed(context, 3)
  end

  test "after a reader key was replaced, the next part is sealed to the new one", context do
    context = start(context, part_ms: 20)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")
    print(connection, "one")
    {pieces, context} = part(context, 1, 1)
    assert pieces == [{1, "one"}]

    {public, private} = SealReader.keypair()
    put_reader(context, context.observer, public)
    print(connection, "two")
    {pieces, context} = part(context, 1, 2, private)
    assert pieces == [{1, "two"}]
    finish(connection)
    assert {%{"sent" => %{"length" => 6}}, _} = closed(context, 1)
  end

  @tag :capture_log
  test "an upgrade that nobody asked for is closed and has an outcome", context do
    context = start(context)

    for {headers, sequence} <- [
          {[{"connection", "keep-alive"}], 1},
          {[{"connection", "close"}], 2}
        ],
        reduce: context do
      context ->
        client = connect(context.socket)
        :ok = :gen_tcp.send(client, upgrade_head("/sftp", sequence, headers))
        assert read_to_end(client) == ""
        assert_receive {:called, _}
        refute_received {:library, _, _}
        {record, context} = record(context)
        assert %{"type" => "outcome", "sequence" => ^sequence, "status" => nil} = record
        context
    end
  end

  describe "a provider that stops" do
    test "stores the open part and a closing first", context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1)
      transfer = connect_to(context, "/sftp", 2)
      type(connection, "typed")
      type(transfer, "bytes")
      # So that the provider and not this connection has the records.
      :gen_tcp.close(elem(context.observer, 0))
      started = System.monotonic_time(:millisecond)
      :ok = stop_supervised(context.name)
      assert System.monotonic_time(:millisecond) - started < 4_000
      assert read_to_end(connection.client) == ""

      records = left(context)
      assert List.last(records)["type"] == "start"

      assert [%{"event" => "opened"}, %{"event" => "content"} = part, closed] =
               Enum.filter(records, &(&1["sequence"] == 1))

      assert pieces(context.opener, part["part"]) == [{0, "typed"}]
      assert closed["reason"] == "provider_stopped"
      assert closed["received"] == %{"length" => 5}

      assert %{"reason" => "provider_stopped"} =
               Enum.find(records, &(&1["sequence"] == 2 and &1["event"] == "closed"))
    end

    test "does not wait for a client that does not read", context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1)
      # The client's side is full long before this has passed.
      :ok = :inet.setopts(connection.library, send_timeout: 500)
      flood = String.duplicate("x", 20 * @mib)
      # The first one is only queued.
      :ok = :gen_tcp.send(connection.library, flood)
      assert {:error, :timeout} = :gen_tcp.send(connection.library, flood)
      started = System.monotonic_time(:millisecond)
      :ok = stop_supervised(context.name)
      assert System.monotonic_time(:millisecond) - started < 4_000
      assert %{"reason" => "provider_stopped"} = Enum.at(left(context), -2)
    end

    test "gives up after some seconds, and the closing is missing", context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1)
      {_, context} = opened(context, 1, "terminal")
      type(connection, "typed")
      :gen_tcp.close(elem(context.observer, 0))
      :ok = :sys.suspend(outcomes(context))
      started = System.monotonic_time(:millisecond)
      :ok = stop_supervised(context.name)
      assert (System.monotonic_time(:millisecond) - started) in 4_000..9_000
      # The opening was acknowledged. The start says that nobody knows the end.
      assert [%{"type" => "start"}] = left(context)
    end

    test "a new connection is closed at once", context do
      context = start(context)
      :ok = Registry.put_meta(Module.concat(context.name, Open), :stopping, true)
      # A request sees it before the handler does.
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, upgrade_head("/terminal", 1, []))
      assert read_to_end(client) == ""
      refute_received {:called, _}
    end
  end

  # `Drain` may have looked for connections already.
  test "a connection that is upgraded while the provider stops is closed at once", context do
    context = start(context)
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, upgrade_head("/waits", 1, []))
    assert_receive {:waits, handler}, 5_000
    :ok = Registry.put_meta(Module.concat(context.name, Open), :stopping, true)
    send(handler, :go)
    assert "HTTP/1.1 101" <> _ = read_to_end(client)
    {_, context} = opened(context, 1, "transfer")
    assert {%{"reason" => "provider_stopped"}, _} = closed(context, 1)
  end

  test "a relay that crashes closes the connection and logs none of its bytes", context do
    context = start(context)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")

    log =
      capture_log(fn ->
        send(relay(context, 1), {:bytes, self(), :no_direction, "hunter2"})
        assert read_to_end(connection.client) == ""
        assert read_to_end(connection.library) == ""
      end)

    assert log =~ "The connection of request 1 could not be recorded."
    refute log =~ "hunter2"
    # What had passed is not known any more.
    assert Outcomes.pending(outcomes(context)) == []
  end

  # Both processes that copy have read something and wait until the relay has recorded it.
  describe "while bytes wait to be recorded," do
    setup context do
      context = start(context)
      connection = connect_to(context, "/terminal", 1)
      {_, context} = opened(context, 1, "terminal")
      type(connection, "typed")
      print(connection, "printed")
      {:ok, context: context, connection: connection}
    end

    test "a relay that crashes takes both copies with it", context do
      %{context: context, connection: connection} = context
      library = Process.monitor(connection.pid)

      log =
        capture_log(fn ->
          end_waiting(context, connection, {:bytes, self(), :no_direction, "hunter2"})
        end)

      assert_receive {:DOWN, ^library, _, _, :shutdown}, 5_000
      assert log =~ "The connection of request 1 could not be recorded."
      for bytes <- ["hunter2", "password", "secret"], do: refute(log =~ bytes)
      # What had passed is not known any more, so there is no closing.
      eventually(fn -> Outcomes.pending(outcomes(context)) == [] end)
    end

    test "a relay that is killed takes both copies with it", context do
      %{context: context, connection: connection} = context
      log = capture_log(fn -> end_waiting(context, connection, :kill) end)
      for bytes <- ["password", "secret"], do: refute(log =~ bytes)
      eventually(fn -> Outcomes.pending(outcomes(context)) == [] end)
    end

    test "a connection that the provider closes takes both copies with it", context do
      %{context: context, connection: connection} = context
      end_waiting(context, connection, {:exos_close, "certificate_revoked"})
      closed = context |> until(&(&1["event"] == "closed")) |> List.last()
      assert closed["reason"] == "certificate_revoked"
      assert closed["received"]["length"] == byte_size("typed")
      assert closed["sent"]["length"] == byte_size("printed")
    end
  end

  # Ends the relay with the message `first`, which it gets before the bytes, or kills it.
  defp end_waiting(context, connection, first) do
    relay = relay(context, 1)
    :erlang.suspend_process(relay)
    if first != :kill, do: send(relay, first)
    :ok = :gen_tcp.send(connection.client, "password")
    :ok = :gen_tcp.send(connection.library, "secret")
    monitors = for pid <- [relay, copying(relay, 0), copying(relay, 1)], do: Process.monitor(pid)
    if first == :kill, do: Process.exit(relay, :kill), else: :erlang.resume_process(relay)
    for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, _, _, _}, 5_000)
    # What was not recorded was not passed on either.
    assert read_to_end(connection.client) == ""
    assert read_to_end(connection.library) == ""
  end

  defp relay(context, sequence) do
    [{pid, _}] = Registry.lookup(Module.concat(context.name, Open), {:connection, sequence})
    pid
  end

  # What a kill leaves is what the disk has at that moment.
  test "after a kill, the parts that were stored are there, and no closing", context do
    context = start(context, part_ms: 20)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")
    # From here on ExOS is away.
    :gen_tcp.close(elem(context.observer, 0))
    print(connection, "one")
    eventually(fn -> length(Outcomes.pending(outcomes(context))) == 1 end)
    [%{"id" => id}] = Outcomes.pending(outcomes(context))

    copy = directory()

    for name <- File.ls!(context.directory),
        name =~ "outcomes.sqlite3",
        do: File.cp!(Path.join(context.directory, name), Path.join(copy, name))

    records = left(%{directory: copy})
    assert [%{"event" => "content", "id" => ^id} = part, %{"type" => "start"}] = records
    assert pieces(context.opener, part["part"]) == [{1, "one"}]
    finish(connection)
  end

  # The records that a provider finds when it starts again.
  defp left(context) do
    again = provider([], state_directory: context.directory, handler: nil, bundle: bundle())
    Outcomes.pending(outcomes(again))
  end

  defp bundle, do: Bundle.routed(provider: "test-provider", version: "1.2.3")

  test "a terminal goes on while ExOS is away, and its records arrive in order", context do
    context = start(context, part_ms: 20)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")
    :gen_tcp.close(elem(context.observer, 0))
    print(connection, "one")
    eventually(fn -> length(Outcomes.pending(outcomes(context))) == 1 end)
    type(connection, "two")
    eventually(fn -> length(Outcomes.pending(outcomes(context))) == 2 end)
    finish(connection)
    eventually(fn -> length(Outcomes.pending(outcomes(context))) == 3 end)

    context = %{context | observer: observe(context.socket)}
    {[{1, "one"}], context} = part(context, 1, 1)
    {[{0, "two"}], context} = part(context, 1, 2)
    assert {%{"reason" => "backend_closed"}, _} = closed(context, 1)
  end

  @tag :capture_log
  test "while records cannot be written, upgrades are refused and a terminal goes on", context do
    context = start(context, part_ms: 20)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")

    # As on a full disk.
    change(
      context,
      "CREATE TRIGGER broken BEFORE INSERT ON outcomes BEGIN SELECT RAISE(ABORT, 'full'); END"
    )

    print(connection, "lost")
    # The part has failed once the next one has begun.
    eventually(fn ->
      print(connection, ".")
      :sys.get_state(outcomes(context)).retry != nil
    end)

    assert {:error, :not_stored} = Outcomes.report(outcomes(context), 9, 200)

    for path <- ["/terminal", "/sftp"] do
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, upgrade_head(path, 2, []))
      assert read_to_end(client) =~ "storage_low"
    end

    events = connect_to(context, "/events", 3)
    print(events, "event")
    type(connection, "still open")
    change(context, "DROP TRIGGER broken")
    finish(connection)

    records = until(context, &(&1["event"] == "closed" and &1["sequence"] == 1))
    closed = List.last(records)
    assert %{"not_stored" => lost} = closed["sent"]["left_out"]
    assert lost in 4..closed["sent"]["length"]
    assert Enum.any?(records, &(&1["type"] == "gap"))
    finish(events)
  end

  # Nothing but the part was lost, so no gap waits that would show that writing fails.
  @tag :capture_log
  test "a part that cannot be written is enough to refuse upgrades", context do
    context = start(context, part_ms: 20)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")

    change(
      context,
      "CREATE TRIGGER broken BEFORE INSERT ON outcomes BEGIN SELECT RAISE(ABORT, 'full'); END"
    )

    print(connection, "lost")
    store = outcomes(context)
    eventually(fn -> :sys.get_state(store).retry != nil end)
    assert :sys.get_state(store).lost == nil
    assert Outcomes.ready(store) == {:error, :storage_low}

    # Trying again after some seconds has to write, or it would find out nothing.
    send(store, :retry)
    assert :sys.get_state(store).retry != nil
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, upgrade_head("/sftp", 2, []))
    assert read_to_end(client) =~ "storage_low"
    refute_received {:called, "/sftp"}
    eventually(fn -> :sys.get_state(store).lost != nil end)

    change(context, "DROP TRIGGER broken")
    transfer = connect_to(context, "/sftp", 3)
    # From now on it does not have to try before each request.
    assert :sys.get_state(store).failing == false
    # The refusal has its outcome in the gap, and finding out has left no record.
    {%{"type" => "gap", "first_sequence" => 2, "count" => 1}, context} = record(context)
    {_, context} = opened(context, 3, "transfer")
    finish(transfer)
    {_, context} = closed(context, 3)
    finish(connection)
    assert {%{"sent" => %{"left_out" => %{"not_stored" => 4}}}, _} = closed(context, 1)
  end

  @tag :capture_log
  test "a part that cannot be written also refuses an upload that was arriving", context do
    context = start(context, part_ms: 20, streamed_bodies: 300_000)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")
    {client, last} = upload(context, "/exec", 2, :crypto.strong_rand_bytes(200_000))

    change(
      context,
      "CREATE TRIGGER broken BEFORE INSERT ON outcomes BEGIN SELECT RAISE(ABORT, 'full'); END"
    )

    print(connection, "lost")
    store = outcomes(context)
    eventually(fn -> :sys.get_state(store).failing end)
    assert :sys.get_state(store).lost == nil
    :ok = :gen_tcp.send(client, last)
    assert read_to_end(client) =~ "storage_low"
    refute_received {:called, "/exec"}
    assert staged(context) == 0

    change(context, "DROP TRIGGER broken")
    {client, last} = upload(context, "/exec", 3, :crypto.strong_rand_bytes(200_000))
    :ok = :gen_tcp.send(client, last)
    assert {"HTTP/1.1 101" <> _, ""} = read_head(client)
    transfer = Map.put(taken(), :client, client)
    {%{"type" => "gap", "first_sequence" => 2, "count" => 1}, context} = record(context)
    {_, context} = opened(context, 3, "transfer")
    finish(transfer)
    {_, context} = closed(context, 3)
    finish(connection)
    assert {%{"sent" => %{"left_out" => %{"not_stored" => 4}}}, _} = closed(context, 1)
  end

  # As on a disk that takes longer than a call to a process usually waits.
  test "a part that is stored late is not counted as missing", context do
    context = start(context, part_ms: 20)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")
    store = outcomes(context)
    # The acknowledgement of the opening is through, so nothing else waits for the store.
    eventually(fn -> Outcomes.pending(store) == [] end)
    :ok = :sys.suspend(store)
    print(connection, "slow")
    Process.sleep(5_500)
    :ok = :sys.resume(store)
    assert {[{1, "slow"}], context} = part(context, 1, 1)
    finish(connection)
    assert {%{"sent" => sent}, _} = closed(context, 1)
    assert sent == %{"length" => 4}
  end

  defp until(context, done?) do
    {record, context} = record(context)
    if done?.(record), do: [record], else: [record | until(context, done?)]
  end

  test "parts count to the records that may wait, and a gap has the closing", context do
    context = start(context, part_ms: 20, outcome_limit: 2)
    :gen_tcp.close(elem(context.observer, 0))
    connection = connect_to(context, "/terminal", 1)
    pending = fn -> Outcomes.pending(outcomes(context)) end
    eventually(fn -> length(pending.()) == 1 end)
    print(connection, "one")
    eventually(fn -> length(pending.()) == 2 end)
    print(connection, "two")
    finish(connection)
    eventually(fn -> length(pending.()) == 3 end)

    assert [%{"event" => "opened"}, %{"number" => 1}, gap] = pending.()
    # The opening is kept, so the gap counts the closing only.
    assert %{"type" => "gap", "first_sequence" => 1, "count" => 1} = gap
  end

  test "a part that does not fit into the sealed content that waits says so", context do
    context = start(context, part_ms: 20, content_limit: 0)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")
    print(connection, "one")
    {record, context} = record(context)
    assert record["part"] == %{"length" => 16, "omitted" => "over_limit"}
    finish(connection)
    # It is in a part, so the closing does not count it.
    assert {%{"sent" => %{"length" => 3} = sent}, _} = closed(context, 1)
    assert map_size(sent) == 1
  end

  test "parts that wait take the room of later ones", context do
    # One sealed part of a few bytes has about 1.6 KB.
    context = start(context, part_ms: 20, content_limit: 2_000)
    connection = connect_to(context, "/terminal", 1)
    {_, context} = opened(context, 1, "terminal")
    :gen_tcp.close(elem(context.observer, 0))
    pending = fn -> Outcomes.pending(outcomes(context)) end
    print(connection, "one")
    eventually(fn -> length(pending.()) == 1 end)
    print(connection, "two")
    eventually(fn -> length(pending.()) == 2 end)
    finish(connection)
    assert [%{"part" => %{"content" => _}}, %{"part" => two} | _] = pending.()
    assert two == %{"length" => 16, "omitted" => "over_limit"}
  end

  test "nothing plain is in the state directory or in the log", context do
    log =
      capture_log(fn ->
        context = start(context, part_ms: 20)
        connection = connect_to(context, "/terminal", 1)
        type(connection, "PASSWORD=hunter2")
        print(connection, "TOKEN=s3cret")
        eventually(fn -> stored(context) =~ "exos-seal/1" end)
        type(connection, "PASSWORD=hunter2")
        # Also not while a part is open, and no name of a socket pair is left.
        for secret <- ["hunter2", "s3cret"], do: refute(stored(context) =~ secret)
        assert Enum.filter(File.ls!(context.directory), &(&1 =~ "relay-")) == []
        send(connection.pid, {:end, :crash})
        assert read_to_end(connection.client) == ""
        for secret <- ["hunter2", "s3cret"], do: refute(stored(context) =~ secret)
      end)

    for secret <- ["hunter2", "s3cret"], do: refute(log =~ secret)
  end

  defp stored(context) do
    for name <- File.ls!(context.directory),
        path = Path.join(context.directory, name),
        File.regular?(path),
        into: "",
        do: File.read!(path)
  end
end
