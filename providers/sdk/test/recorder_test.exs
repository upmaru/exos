defmodule ExOS.Provider.RecorderTest do
  @moduledoc """
  Task 2.8 of `add-routed-workload-providers`: one outcome for every routed request, with its
  bodies sealed. The test is the router, the backend and ExOS, over real Unix sockets. Bodies
  are opened with the private key of the test, by the reader that core's tests use.
  """
  use ExUnit.Case, async: true
  import ExOS.Provider.Fixture
  import ExOS.Provider.UploadFixture
  import ExUnit.CaptureLog
  alias ExOS.Provider.{Bundle, Drain, Follower, Listener, Outcomes, Routed, Seal, Server}
  alias ExOS.SealReader

  @kept 65_536

  defmodule Backend do
    @moduledoc "Runs the function that the test gave for this path."
    def init(req, answers), do: {:ok, answers[:cowboy_req.path(req)].(req), answers}

    def body(req, read \\ "") do
      case :cowboy_req.read_body(req) do
        {:ok, rest, req} -> {read <> rest, req}
        {:more, part, req} -> body(req, read <> part)
      end
    end
  end

  defmodule PlugBackend do
    @behaviour Plug
    @impl true
    def init(options), do: options

    @impl true
    def call(conn, _) do
      :ok = Routed.created(conn, "container-2")
      Plug.Conn.send_resp(conn, 201, "made")
    end
  end

  defmodule Upgrade do
    def init(req, state), do: {:cowboy_websocket, req, state}
    def websocket_handle(_, state), do: {[], state}
    def websocket_info(_, state), do: {[], state}
  end

  setup_all do
    {public, private} = SealReader.keypair()
    Map.merge(key(), %{reader: public, opener: private})
  end

  # A provider with no operations. `answers` has a function for each path.
  defp start(context, answers, opts \\ []) do
    defaults = [
      routed: {Backend, answers},
      streamed_bodies: 1_000_000,
      bundle: Bundle.routed(provider: "test-provider", version: "1.2.3"),
      handler: nil
    ]

    provider = provider([], Keyword.merge(defaults, opts))
    {%{"type" => "start"}, observer} = acknowledge_frame(observe(provider.socket))
    put_reader(provider, observer, context.reader)
    context |> Map.merge(provider) |> Map.merge(%{observer: observer, answers: answers})
  end

  defp echo do
    %{
      "/echo" => fn req ->
        {body, req} = Backend.body(req)
        :cowboy_req.reply(200, %{}, body, req)
      end
    }
  end

  # One request that the router admitted as `sequence`, read to the end.
  defp send_request(context, sequence, path, body, opts \\ []) do
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, request_wire(context, sequence, path, body, opts))
    answer = read_to_end(client)
    [_, status | _] = String.split(answer, " ", parts: 3)
    {String.to_integer(status), answer}
  end

  defp request_wire(context, sequence, path, body, opts) do
    signed = if opts[:streamed], do: [], else: inline(context, body)
    admission = if sequence, do: [{"exos-journal-sequence", "#{sequence}"}], else: []
    headers = [{"connection", "close"} | admission] ++ Keyword.get(opts, :headers, [])
    opts = Keyword.take(opts, [:method, :framing])
    wire(context, body, [path: path, headers: headers] ++ opts ++ signed)
  end

  # The next record is the outcome of this request.
  defp outcome(context, sequence) do
    {record, observer} = acknowledge_frame(context.observer)
    assert %{"type" => "outcome", "sequence" => ^sequence} = record
    {record, %{context | observer: observer}}
  end

  defp open(context, %{"length" => length, "content" => content} = body) do
    assert map_size(body) == 2
    assert %{"id" => id, "key_id" => _, "sealed" => sealed} = content
    opened = SealReader.open(context.opener, "journal/host-1/#{id}", sealed)
    assert byte_size(opened) == length
    opened
  end

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp outcomes(context), do: Server.outcomes(context.name)

  # Everything that the provider has on its disk.
  defp stored(context) do
    for name <- File.ls!(context.directory),
        path = Path.join(context.directory, name),
        File.regular?(path),
        into: "",
        do: File.read!(path)
  end

  # Writes to the store fail as they do on a full disk.
  defp break(context) do
    sql = "CREATE TRIGGER broken BEFORE INSERT ON outcomes BEGIN SELECT RAISE(ABORT, 'full'); END"
    change(context, sql)
  end

  defp change(context, sql) do
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(context.directory, "outcomes.sqlite3"))
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
  end

  describe "a request that changes something" do
    test "has both bodies, sealed up to 64 KiB and as a digest above", context do
      context = start(context, echo())

      cases =
        for size <- [1, @kept, @kept + 1], streamed <- [false, true], do: {size, streamed}

      for {{size, streamed}, sequence} <- Enum.with_index(cases, 1), reduce: context do
        context ->
          body = :crypto.strong_rand_bytes(size)

          assert {200, answer} =
                   send_request(context, sequence, "/echo", body, streamed: streamed)

          assert String.ends_with?(answer, body)
          {record, context} = outcome(context, sequence)
          assert %{"status" => 200, "resource" => nil} = record

          for name <- ["request", "response"] do
            if size <= @kept,
              do: assert(open(context, record[name]) == body),
              else: assert(record[name] == %{"length" => size, "sha256" => sha256(body)})
          end

          if size <= @kept,
            do: refute(record["request"]["content"]["id"] == record["response"]["content"]["id"])

          context
      end
    end

    test "has a length of 0 for an empty answer, and no request without a body", context do
      context = start(context, %{"/empty" => &:cowboy_req.reply(204, &1)})
      assert {204, _} = send_request(context, 1, "/empty", "")
      {record, _} = outcome(context, 1)
      assert %{"status" => 204, "response" => %{"length" => 0}} = record
      refute is_map_key(record, "request")
    end

    test "has an answer that came in parts, or from a file", context do
      path = Path.join(directory(), "answer")
      content = :crypto.strong_rand_bytes(200_000)
      File.write!(path, content)

      file = fn offset, size ->
        &:cowboy_req.reply(200, %{}, {:sendfile, offset, size, path}, &1)
      end

      answers = %{
        "/parts" => fn req ->
          req = :cowboy_req.stream_reply(200, req)
          for part <- ["one ", ["t", "wo "]], do: :cowboy_req.stream_body(part, :nofin, req)
          :cowboy_req.stream_body("three", :fin, req)
          req
        end,
        "/short" => file.(10, 1_000),
        "/long" => file.(10, 150_000)
      }

      context = start(context, answers)
      {200, _} = send_request(context, 1, "/parts", "")
      {record, context} = outcome(context, 1)
      assert open(context, record["response"]) == "one two three"

      {200, _} = send_request(context, 2, "/short", "")
      {record, context} = outcome(context, 2)
      assert open(context, record["response"]) == binary_part(content, 10, 1_000)

      {200, _} = send_request(context, 3, "/long", "")
      {record, _} = outcome(context, 3)
      digest = sha256(binary_part(content, 10, 150_000))
      assert record["response"] == %{"length" => 150_000, "sha256" => digest}
    end

    test "names what it made, and a wrong ID costs only the ID", context do
      made = fn id ->
        fn req ->
          :ok = Routed.created(req, id)
          :cowboy_req.reply(201, %{}, "made", req)
        end
      end

      answers = %{
        "/made" => made.("container-1"),
        "/wrong" => made.("private name"),
        "/none" => made.(nil)
      }

      context = start(context, answers)
      assert {201, _} = send_request(context, 1, "/made", "")
      {record, context} = outcome(context, 1)
      assert record["resource"] == "container-1"

      log =
        capture_log(fn ->
          for {path, sequence} <- [{"/wrong", 2}, {"/none", 3}], reduce: context do
            context ->
              assert {201, _} = send_request(context, sequence, path, "")
              {record, context} = outcome(context, sequence)
              assert %{"status" => 201, "resource" => nil} = record
              assert open(context, record["response"]) == "made"
              context
          end
        end)

      assert log =~ "The resource of request 2 has an ID that ExOS refuses."
      refute log =~ "private name"

      plug = start(context, %{}, routed: {Plug.Cowboy.Handler, {PlugBackend, []}})
      assert {201, _} = send_request(plug, 4, "/", "")
      {record, _} = outcome(plug, 4)
      assert record["resource"] == "container-2"
    end

    test "is sealed to the key of the moment when it ends", context do
      context = start(context, waiting())
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, request_wire(context, 1, "/wait", "body", []))
      assert_receive {:waits, pid}, 5_000

      {public, private} = SealReader.keypair()
      %{"key_id" => key_id} = put_reader(context, context.observer, public)
      send(pid, :go)
      assert "HTTP/1.1 200" <> _ = read_to_end(client)
      {record, _} = outcome(context, 1)
      assert record["request"]["content"]["key_id"] == key_id
      assert open(%{context | opener: private}, record["request"]) == "body"
      assert open(%{context | opener: private}, record["response"]) == "answer"
    end

    test "loses only its bodies when the key is withdrawn meanwhile", context do
      context = start(context, waiting())
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, request_wire(context, 1, "/wait", "body", []))
      assert_receive {:waits, pid}, 5_000

      put_reader(context, context.observer, nil)
      send(pid, :go)
      assert "HTTP/1.1 200" <> _ = read_to_end(client)
      {record, context} = outcome(context, 1)
      assert %{"status" => 200, "request" => request, "response" => response} = record
      assert request == %{"length" => 4, "omitted" => "reader_key_unavailable"}
      assert response == %{"length" => 6, "omitted" => "reader_key_unavailable"}

      # The next one is refused before the backend hears of it.
      assert {503, answer} = send_request(context, 2, "/wait", "body")
      assert answer =~ ~s("reader_key_unavailable")
      refute_received {:waits, _}
    end
  end

  defp waiting do
    test = self()

    %{
      "/wait" => fn req ->
        {_, req} = Backend.body(req)
        send(test, {:waits, self()})
        receive do: (:go -> :ok)
        :cowboy_req.reply(200, %{}, "answer", req)
      end
    }
  end

  test "an answer to a read leaves only its size", context do
    large = String.duplicate("private", 20_000)

    answers =
      Map.merge(echo(), %{
        "/info" => &:cowboy_req.reply(200, %{}, "private", &1),
        "/large" => &:cowboy_req.reply(200, %{}, large, &1)
      })

    context = start(context, answers)

    cases = [
      {"GET", "/info", 7},
      {"GET", "/large", byte_size(large)},
      {"OPTIONS", "/info", 7},
      # The answer to a HEAD has no body.
      {"HEAD", "/info", 0}
    ]

    context =
      for {{method, path, length}, sequence} <- Enum.with_index(cases, 1), reduce: context do
        context ->
          assert {200, _} = send_request(context, sequence, path, "", method: method)
          {record, context} = outcome(context, sequence)
          assert %{"status" => 200, "response" => %{"length" => ^length} = response} = record
          assert map_size(response) == 1
          refute is_map_key(record, "request")
          context
      end

    # What a read was asked is kept, if it has a body.
    assert {200, _} = send_request(context, 9, "/echo", "question", method: "GET")
    {record, context} = outcome(context, 9)
    assert open(context, record["request"]) == "question"
    assert record["response"] == %{"length" => 8}
  end

  describe "without a reader key" do
    test "changes are refused and reads are served", context do
      test = self()

      answers = %{
        "/any" => fn req ->
          send(test, :called)
          :cowboy_req.reply(200, %{}, "answer", req)
        end
      }

      context = start(context, answers)

      # The provider starts without one.
      other = provider([], routed: {Backend, answers}, streamed_bodies: 1_000_000)
      assert Outcomes.reader(outcomes(other)) == nil
      {_, observer} = acknowledge_frame(observe(other.socket))
      put_reader(context, context.observer, nil)

      for context <- [context, Map.merge(context, Map.put(other, :observer, observer))] do
        cases = [
          {"POST", "", []},
          {"PUT", "body", []},
          {"DELETE", "", []},
          {"POST", "x", [streamed: true]}
        ]

        context =
          for {{method, body, opts}, sequence} <- Enum.with_index(cases, 1), reduce: context do
            context ->
              opts = [method: method] ++ opts
              assert {503, answer} = send_request(context, sequence, "/any", body, opts)
              assert answer =~ ~s("code":"reader_key_unavailable")
              assert answer =~ ~s("retryable":true)
              {record, context} = outcome(context, sequence)
              assert %{"status" => 503, "resource" => nil} = record
              for name <- ["request", "response"], do: refute(is_map_key(record, name))
              context
          end

        refute_received :called
        assert {200, _} = send_request(context, 8, "/any", "question", method: "GET")
        assert_received :called
        {record, _} = outcome(context, 8)
        assert record["request"] == %{"length" => 8, "omitted" => "reader_key_unavailable"}
      end
    end

    test "a change whose upload was still running is refused too", context do
      context = start(context, echo())
      wire = IO.iodata_to_binary(request_wire(context, 1, "/echo", "body", streamed: true))
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - 1))
      open = Module.concat(context.name, Open)
      eventually(fn -> Registry.count(open) == 1 end)
      put_reader(context, context.observer, nil)
      :ok = :gen_tcp.send(client, binary_part(wire, byte_size(wire), -1))
      assert "HTTP/1.1 503" <> _ = read_to_end(client)
      {record, _} = outcome(context, 1)
      assert %{"status" => 503} = record
      refute is_map_key(record, "request")
    end

    test "a message that is no key ends the connection and changes nothing", context do
      context = start(context, echo())
      before = Outcomes.reader(outcomes(context))
      assert %{host_id: "host-1"} = before
      good = %{"host_id" => "h", "key_id" => "k", "public_key" => encode(context.reader)}

      for reader <- [
            %{},
            "none",
            %{good | "public_key" => "none"},
            %{good | "public_key" => encode("short")},
            %{good | "host_id" => nil},
            Map.put(good, "more", 1)
          ] do
        {socket, _} = observer = observe(context.socket)
        :ok = send_frame(observer, %{"type" => "reader_key", "reader" => reader})
        # A close with the status 1008.
        assert read_to_end(socket) =~ <<1008::16>>
        assert Outcomes.reader(outcomes(context)) == before
      end
    end
  end

  test "a routed request needs an admission", context do
    test = self()
    answers = %{"/any" => fn req -> send(test, :called) && :cowboy_req.reply(200, req) end}
    context = start(context, answers)

    for method <- ["GET", "POST"], sequence <- [nil, "0", "01", "x"] do
      assert {403, answer} = send_request(context, sequence, "/any", "", method: method)
      assert answer =~ ~s("code":"admission_required")
      assert answer =~ ~s("retryable":false)
    end

    refute_received :called
    # None of them left a record.
    assert {200, _} = send_request(context, 7, "/any", "")
    assert {_, _} = outcome(context, 7)
  end

  @tag :capture_log
  test "a handler that crashes has an outcome, with what was sent", context do
    answers = %{
      "/crash" => fn _ -> exit(:crashed) end,
      "/late" => fn req ->
        :cowboy_req.stream_body("part", :nofin, :cowboy_req.stream_reply(200, req))
        exit(:crashed)
      end
    }

    context = start(context, answers)
    # Cowboy leaves the connection open after a crash.
    crash = fn sequence, path ->
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, request_wire(context, sequence, path, "body", []))
      {"HTTP/1.1 " <> <<status::binary-size(3), _::binary>>, _} = read_head(client)
      status
    end

    assert crash.(1, "/crash") == "500"
    {record, context} = outcome(context, 1)
    assert %{"status" => 500, "response" => %{"length" => 0}} = record
    assert open(context, record["request"]) == "body"

    assert crash.(2, "/late") == "200"
    {record, context} = outcome(context, 2)
    assert record["status"] == 200
    assert open(context, record["response"]) == "part"
  end

  # So `opsmaru_containers` ends a request that the host cancels.
  test "an answer that the handler cuts off has an outcome", context do
    cut = fn req ->
      :cowboy_req.cast({:switch_protocol, %{}, Opsmaru.Containers.Docker.CowboyCloser, nil}, req)
      req
    end

    answers = %{
      "/begun" => fn req ->
        req = :cowboy_req.stream_reply(200, req)
        :ok = :cowboy_req.stream_body("part", :nofin, req)
        cut.(req)
      end,
      "/refused" => &cut.(:cowboy_req.reply(403, %{}, "cancelled", &1))
    }

    context = start(context, answers)
    {200, answer} = send_request(context, 1, "/begun", "body")
    refute String.ends_with?(answer, "0\r\n\r\n")
    {record, context} = outcome(context, 1)
    assert record["status"] == 200
    assert open(context, record["request"]) == "body"
    assert open(context, record["response"]) == "part"

    {403, _} = send_request(context, 2, "/refused", "")
    {record, _} = outcome(context, 2)
    assert record["status"] == 403
    assert open(context, record["response"]) == "cancelled"
  end

  test "each request on one connection has its own outcome, and an upgrade has none yet",
       context do
    context = start(context, echo())
    client = connect(context.socket)

    context =
      for {sequence, body} <- [{1, "one"}, {2, "two"}], reduce: context do
        context ->
          headers = [{"exos-journal-sequence", "#{sequence}"}]
          signed = inline(context, body)
          wire = wire(context, body, [path: "/echo", headers: headers] ++ signed)
          :ok = :gen_tcp.send(client, wire)
          {"HTTP/1.1 200" <> _, rest} = read_head(client)
          assert read(client, rest, 3) == body
          {record, context} = outcome(context, sequence)
          assert open(context, record["request"]) == body
          context
      end

    # The connection is open, and none of its requests is.
    eventually(fn -> Registry.count(Module.concat(context.name, Open)) == 0 end)
    assert {:error, :timeout} = :gen_tcp.recv(client, 0, 0)

    context = start(context, %{}, routed: {Upgrade, []})

    upgrade = [
      {"connection", "Upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-version", "13"},
      {"sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16))},
      {"exos-journal-sequence", "3"}
    ]

    client = connect(context.socket)
    :ok = :gen_tcp.send(client, head("GET", "/", upgrade))
    assert {"HTTP/1.1 101" <> _, _} = read_head(client)
    :gen_tcp.close(client)
    eventually(fn -> Registry.count(Module.concat(context.name, Open)) == 0 end)
    assert Outcomes.pending(outcomes(context)) == []
  end

  describe "an ordinary stop" do
    test "ends the requests that are open and stores their outcomes", context do
      test = self()

      answers =
        Map.put(waiting(), "/part", fn req ->
          req = :cowboy_req.stream_reply(200, req)
          :cowboy_req.stream_body("part", :nofin, req)
          send(test, {:waits, self()})
          Process.sleep(:infinity)
        end)

      context = start(context, answers)

      clients =
        for {path, sequence} <- [{"/wait", 1}, {"/part", 2}] do
          client = connect(context.socket)
          :ok = :gen_tcp.send(client, request_wire(context, sequence, path, "body", []))
          assert_receive {:waits, _}, 5_000
          client
        end

      # The body of this one never ends.
      wire = IO.iodata_to_binary(request_wire(context, 3, "/wait", "body", []))
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - 1))
      eventually(fn -> Registry.count(Module.concat(context.name, Open)) == 3 end)
      # So that the provider and not this connection has the outcomes.
      :gen_tcp.close(elem(context.observer, 0))

      started = System.monotonic_time(:millisecond)
      :ok = stop_supervised(context.name)
      assert System.monotonic_time(:millisecond) - started < 4_000

      # Nobody is told that a request ended well.
      assert [first, second, third] = Enum.map(clients ++ [client], &read_to_end/1)
      assert {first, third} == {"", ""}
      assert "HTTP/1.1 200" <> _ = second

      again = provider([], state_directory: context.directory, routed: {Backend, answers})
      records = Outcomes.pending(outcomes(again))
      assert [one, two, three, %{"type" => "start"}] = Enum.sort_by(records, & &1["sequence"])
      assert List.last(records)["type"] == "start"

      assert %{"sequence" => 1, "status" => nil, "request" => request} = one
      assert open(context, request) == "body"
      refute is_map_key(one, "response")
      assert %{"sequence" => 2, "status" => 200, "response" => response} = two
      assert open(context, response) == "part"
      assert %{"sequence" => 3, "status" => nil} = three
      refute is_map_key(three, "request")
    end

    test "takes no new request on a connection that is open", context do
      context = start(context, waiting())
      :ok = Registry.put_meta(Module.concat(context.name, Open), :stopping, true)
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, request_wire(context, 1, "/wait", "body", []))
      assert read_to_end(client) == ""
      refute_received {:waits, _}
      assert {%{"status" => nil}, _} = outcome(context, 1)
    end
  end

  # `Follower` runs beside the listener, and may crash without a word to any client.
  @tag :capture_log
  test "a crash of the follower ends no open request", context do
    test = self()

    answer = fn req ->
      send(test, {:waits, self()})
      receive do: (:go -> :cowboy_req.reply(200, %{}, "done", req))
    end

    context = start(context, %{"/wait" => answer}, handler: ExOS.Provider.TestHandler)
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, request_wire(context, 1, "/wait", "body", []))
    assert_receive {:waits, handler}, 5_000

    child = fn module ->
      children = Supervisor.which_children(context.name)
      Enum.find_value(children, fn {id, pid, _, _} -> if id == module, do: pid end)
    end

    {follower, drain} = {child.(Follower), child.(Drain)}
    Process.exit(follower, :kill)
    eventually(fn -> is_pid(child.(Follower)) and child.(Follower) != follower end)
    assert child.(Drain) == drain

    send(handler, :go)
    assert read_to_end(client) =~ "done"
    assert {%{"status" => 200}, _} = outcome(context, 1)
  end

  test "what does not fit is left out, and the outcome stays", context do
    # Sealed, the first body takes about 2,900 bytes and the second about 1,500.
    context = start(context, echo(), content_limit: 5_000)
    # The records wait here, and one that is acknowledged gives its room back.
    :gen_tcp.close(elem(context.observer, 0))
    body = String.duplicate("x", 1_000)
    for sequence <- 1..2, do: assert({200, _} = send_request(context, sequence, "/echo", body))
    assert [first, second] = Outcomes.pending(outcomes(context))
    assert open(context, first["request"]) == body
    left_out = %{"length" => 1_000, "omitted" => "over_limit"}
    assert first["response"] == left_out
    assert %{"status" => 200, "request" => ^left_out, "response" => ^left_out} = second

    :ok = Outcomes.acknowledge(outcomes(context), first["id"])
    assert {200, _} = send_request(context, 3, "/echo", body)
    assert [_, third] = Outcomes.pending(outcomes(context))
    assert open(context, third["request"]) == body
  end

  test "a limit below what already waits leaves out only sealed content", context do
    context = start(context, echo())
    :gen_tcp.close(elem(context.observer, 0))
    body = String.duplicate("x", 1_000)
    assert {200, _} = send_request(context, 1, "/echo", body)
    :ok = stop_supervised(context.name)

    opts = [state_directory: context.directory, routed: {Backend, echo()}, content_limit: 100]
    again = provider([], opts)
    outcomes = Server.outcomes(again.name)
    large = %{"length" => 70_000, "sha256" => sha256("large")}
    sealed = %{"length" => 1, "content" => %{"id" => "i", "key_id" => "k", "sealed" => "s"}}
    :ok = Outcomes.report(outcomes, 2, 403)
    :ok = Outcomes.report(outcomes, 3, 200, %{response: %{"length" => 0}})
    :ok = Outcomes.report(outcomes, 4, 200, %{request: large, response: sealed})

    assert [first, _start, second, third, fourth] = Outcomes.pending(outcomes)
    assert open(context, first["request"]) == body
    for name <- ["request", "response"], do: refute(is_map_key(second, name))
    assert third["response"] == %{"length" => 0}
    refute is_map_key(third, "request")
    assert fourth["request"] == large
    assert fourth["response"] == %{"length" => 1, "omitted" => "over_limit"}
  end

  @tag :capture_log
  test "while outcomes cannot be written, changes are refused and reads are served", context do
    test = self()

    answers = %{
      "/any" => fn req ->
        send(test, :called)
        :cowboy_req.reply(200, %{}, "", req)
      end
    }

    context = start(context, answers)
    break(context)
    # This one shows it. Before it nobody could know.
    assert {200, _} = send_request(context, 1, "/any", "")
    assert_received :called

    assert {503, answer} = send_request(context, 2, "/any", "")
    assert answer =~ ~s("code":"storage_low")
    refute_received :called
    assert {200, _} = send_request(context, 3, "/any", "", method: "GET")
    assert_received :called

    change(context, "DROP TRIGGER broken")
    # The gap comes first, and then the change is served.
    assert {200, _} = send_request(context, 4, "/any", "")
    {gap, observer} = acknowledge_frame(context.observer)
    assert %{"type" => "gap", "first_sequence" => 1, "last_sequence" => 3, "count" => 3} = gap
    assert {%{"status" => 200}, _} = outcome(%{context | observer: observer}, 4)
  end

  test "no plain body is in the state directory", context do
    context = start(context, waiting())
    secret = "a-password-that-nobody-may-read"

    context =
      for {sequence, streamed} <- [{1, false}, {2, true}], reduce: context do
        context ->
          client = connect(context.socket)
          wire = request_wire(context, sequence, "/wait", secret, streamed: streamed)
          :ok = :gen_tcp.send(client, wire)
          assert_receive {:waits, pid}, 5_000
          # A file without a name is not in the directory, but it takes from the room.
          options = :ranch.get_protocol_options(Module.concat(context.name, Listener))
          assert :atomics.get(options.cowboy.exos_uploads.staged, 1) == 0
          refute stored(context) =~ secret
          send(pid, :go)
          assert "HTTP/1.1 200" <> _ = read_to_end(client)
          {record, observer} = read_frame(context.observer)
          # It is on the disk now, and not acknowledged.
          assert stored(context) =~ binary_part(record["request"]["content"]["sealed"], 0, 60)
          refute stored(context) =~ secret
          refute stored(context) =~ Base.encode16(:crypto.hash(:sha256, secret), case: :lower)
          assert open(context, record["request"]) == secret
          :ok = send_frame(observer, %{"type" => "acknowledge", "id" => record["id"]})
          %{context | observer: observer}
      end

    assert context.observer
  end

  test "a batch has at most 1 MiB", context do
    context = start(context, echo())
    :gen_tcp.close(elem(context.observer, 0))
    body = :crypto.strong_rand_bytes(@kept)
    for sequence <- 1..12, do: assert({200, _} = send_request(context, sequence, "/echo", body))

    pending = Outcomes.pending(outcomes(context))
    bytes = pending |> Enum.map(&byte_size(Jason.encode!(&1))) |> Enum.sum()
    assert bytes <= 1_048_576
    # One more would be too much.
    assert bytes + div(bytes, length(pending)) > 1_048_576
    assert Enum.all?(pending, &(byte_size(Jason.encode!(&1)) <= 262_144))

    :ok = Outcomes.acknowledge(outcomes(context), List.last(pending)["id"])
    next = Outcomes.pending(outcomes(context))
    assert hd(next)["sequence"] == length(pending) + 1
  end

  test "a key that cannot be used leaves the body out", _ do
    # It has the right size and fails the check of ML-KEM.
    bad = %{host_id: "h", key_id: "k", public_key: :binary.copy(<<255>>, 1_216)}
    assert Seal.content(bad, "body") == :error
  end
end
