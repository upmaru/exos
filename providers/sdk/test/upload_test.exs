defmodule ExOS.ProviderKit.UploadTest do
  @moduledoc """
  Tasks 5.2, 5.5 and 5.6 of `define-gateway-assertions`: a body reaches a routed handler only
  after it has verified, and uploads leave room for the receipts. Each case runs with a
  handler that reads through Cowboy and with one that reads through Plug. The sender and
  the backend are the test's own.

  Task 2.7 of `add-routed-workload-providers`: a request whose body is refused or never ends
  has one outcome.

  Task 2.8 there: uploads while the provider has no reader key, or cannot write outcomes.
  """
  use ExUnit.Case, async: true
  import ExOS.ProviderKit.Fixture
  import ExOS.ProviderKit.UploadFixture
  import ExUnit.CaptureLog
  alias ExOS.ProviderKit.{Bundle, Listener, Outcomes, Server}
  alias ExOS.SealReader

  @vector "../../../test/fixtures/gateway-assertion-v1.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  @limit 4_194_304
  @record_bytes 3_365
  # Room for the largest upload here.
  @room 5_000_000

  defmodule Commit do
    @moduledoc "Reports its start, reads the body in several parts and commits it."
    def commit(observer, headers, read) do
      send(observer, :started)
      body = read.()
      send(observer, {:committed, body, headers})
    end
  end

  defmodule CowboyBackend do
    def init(req, observer) do
      Commit.commit(observer, :cowboy_req.headers(req), fn -> body(req, "") end)
      {:ok, :cowboy_req.reply(200, %{}, "", req), observer}
    end

    defp body(req, read) do
      case :cowboy_req.read_body(req, %{length: 1_000_000}) do
        {:ok, rest, _} -> read <> rest
        {:more, part, req} -> body(req, read <> part)
      end
    end
  end

  defmodule PlugBackend do
    @behaviour Plug
    @impl true
    def init(observer), do: observer

    @impl true
    def call(conn, observer) do
      Commit.commit(observer, Map.new(conn.req_headers), fn -> body(conn, "") end)
      Plug.Conn.send_resp(conn, 200, "")
    end

    defp body(conn, read) do
      case Plug.Conn.read_body(conn, length: 1_000_000, read_length: 100_000) do
        {:ok, rest, _} -> read <> rest
        {:more, part, conn} -> body(conn, read <> part)
      end
    end
  end

  defmodule StepBackend do
    @moduledoc "Does what the test says, in the request process."
    def init(req, run), do: {:ok, run.(req), run}
  end

  setup_all do
    key()
  end

  for {name, routed} <- [
        {"Cowboy", {CowboyBackend, []}},
        {"Plug", {Plug.Cowboy.Handler, {PlugBackend, []}}}
      ] do
    describe "a handler that reads through #{name}" do
      setup do
        uploads = directory()

        routed =
          case unquote(Macro.escape(routed)) do
            {Plug.Cowboy.Handler, {plug, _}} -> {Plug.Cowboy.Handler, {plug, self()}}
            {handler, _} -> {handler, self()}
          end

        socket = listener(routed: routed, uploads: {uploads, @room})
        %{socket: socket, uploads: uploads, routed: routed}
      end

      test "gets exactly the bytes before the record, and their length", context do
        for size <- [0, 1, @record_bytes, 100_000, @limit, @limit + 1] do
          body = :crypto.strong_rand_bytes(size)
          assert {200, _} = upload(context, body)
          assert_received :started
          assert_received {:committed, ^body, headers}
          assert headers["content-length"] == Integer.to_string(size)
          assert headers["exos-assertion"]

          for name <- ~w(transfer-encoding exos-gateway-key),
              do: refute(is_map_key(headers, name))

          assert File.ls!(context.uploads) == []
        end
      end

      test "gets the same however the bytes are split", context do
        body = :crypto.strong_rand_bytes(5_000)

        for size <- [1, 7, @record_bytes - 1, @record_bytes, 5_000, 8_000] do
          assert {200, _} = upload(context, body, chunk: size)
          assert_received {:committed, ^body, _}
        end
      end

      test "accepts the shared vector and refuses its three wrong records", context do
        body = decode(@vector["body"])
        records = @vector["end_records"]
        [%{"keys" => [key]}] = @vector["seed"]["gateways"]
        opts = [assertion: @vector["assertion"], key: key["public_key"]]

        assert {200, _} = upload(context, body, [record: decode(records["valid"])] ++ opts)
        assert_received {:committed, ^body, _}
        flush()

        for name <- ~w(wrong_length changed_digest other_assertion) do
          assert refused(context, body, [record: decode(records[name])] ++ opts), name
        end
      end

      test "never starts for a body that is not the signed one", context do
        body = :crypto.strong_rand_bytes(@limit + 1)
        record = record(context, "upload-0000000001", body)
        <<byte, shorter::binary>> = body
        <<magic::binary-size(16), rest::binary>> = record
        <<length::64, digest::binary-size(32), signature::binary>> = rest
        <<first, others::binary>> = digest

        for {sent, record} <- [
              {<<Bitwise.bxor(byte, 1), shorter::binary>>, record},
              {shorter, record},
              {body <> "x", record},
              {body, ""},
              {"", ""},
              {body, binary_part(record, 0, @record_bytes - 1)},
              {body, binary_part(record, 1, @record_bytes - 1)},
              {body, record <> <<0>>},
              {body, record <> record},
              {body, String.upcase(magic) <> rest},
              # Only the record is wrong. Its signature is the one for this body.
              {body, <<magic::binary, length + 1::64, digest::binary, signature::binary>>},
              {body,
               <<magic::binary, length::64, Bitwise.bxor(first, 1), others::binary>> <> signature},
              {body, record(context, "upload-0000000002", body)}
            ] do
          assert refused(context, sent, record: record)
        end
      end

      test "never starts for a request that ends early", context do
        body = :crypto.strong_rand_bytes(100_000)
        wire = IO.iodata_to_binary(wire(context, body, []))
        # Without the last chunk the record is there, and the request is not complete.
        for missing <- [1, 2, 5, 6, @record_bytes, 90_000] do
          client = connect(context.socket)
          :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - missing))
          :ok = :gen_tcp.shutdown(client, :write)
          assert read_to_end(client) == ""
          refute_received :started
          assert File.ls!(context.uploads) == []
        end
      end

      test "never starts without the key that signed the assertion", context do
        {other, _} = :crypto.generate_key(:mldsa65, [])
        key = encode(context.public)

        for key <- [nil, "", "none", encode(other), key <> "AA", key <> "=", "#{key}, #{key}"] do
          assert refused(context, "body", key: key)
        end

        assert refused(context, "", key: nil, framing: :length, record: "")
        # The sender can send everything although the answer comes first.
        assert refused(context, :crypto.strong_rand_bytes(@limit + 1), key: nil)
      end

      test "never starts for an assertion that the key did not sign", context do
        [version, payload, signature] = String.split(assertion(context, "upload-1"), ".")
        changed = payload |> decode() |> String.replace("upload-1", "upload-2") |> encode()

        for {payload, signature} <- [
              {changed, signature},
              {payload, ""},
              {payload, "%"},
              {payload, encode(decode(signature) <> <<0>>)}
            ] do
          assertion = Enum.join([version, payload, signature], ".")
          assert refused(context, "body", assertion: assertion, id: "upload-2")
        end

        opts = [assertion: assertion(context, nil), record: "", framing: :length]
        assert refused(context, "body", opts)
      end

      test "commits once when the answer is lost", context do
        client = connect(context.socket)
        :ok = :gen_tcp.send(client, wire(context, "body", []))
        assert_receive {:committed, "body", _}, 5_000
        :gen_tcp.close(client)
        assert_received :started
        refute_receive _, 200
        assert File.ls!(context.uploads) == []
      end

      test "gets no streamed body unless the provider was told to take them", context do
        socket = listener(routed: context.routed)
        assert refused(%{context | socket: socket}, "body", [])
      end

      test "gets no body of unknown length without a streamed assertion", context do
        inline = assertion(context, "upload-0000000001", %{"length" => 4, "sha256" => "00"})

        for assertion <- [nil, "v1.none", inline], path <- ["/images/load", "/provider/plans"] do
          assert refused(context, "body", assertion: assertion, path: path, record: "")
        end
      end

      test "gets an inline body that is the signed one", context do
        # A provider without uploads takes them too.
        for socket <- [context.socket, listener(routed: context.routed)],
            size <- [0, 1, 100_000, @limit] do
          body = :crypto.strong_rand_bytes(size)
          assert {200, _} = upload(%{context | socket: socket}, body, inline(context, body))
          assert_received :started
          assert_received {:committed, ^body, headers}
          assert headers["content-length"] == Integer.to_string(size)
        end
      end

      test "never starts for an inline body that is not the signed one", context do
        for {body, signed} <- [
              {"bodY", "body"},
              {"body!", "body"},
              {"bod", "body"},
              {"", "body"},
              {"body", ""}
            ] do
          assert refused(context, body, inline(context, signed))
        end

        assert refused(context, "body", [framing: :chunked] ++ inline(context, "body"))
        # Core admits no inline body of this size.
        large = :crypto.strong_rand_bytes(@limit + 1)
        assert refused(context, large, inline(context, large))

        for claim <- [nil, %{}, %{"length" => 0, "sha256" => "00"}, %{"length" => 0}] do
          opts = [assertion: assertion(context, "inline-1", claim), record: "", framing: :length]
          assert refused(context, "", opts)
          assert refused(context, "body", opts)
        end
      end

      test "gets no body without an assertion, whatever the path looks like", context do
        for assertion <- [nil, "v1.none", "none"],
            path <- ~w(/images/load /provider/../images/load /provider/%2e%2e/images/load) do
          opts = [assertion: assertion, record: "", framing: :length, path: path]
          assert refused(context, "body", opts)
        end
      end

      test "never starts for an inline body that ends early", context do
        client = connect(context.socket)
        wire = IO.iodata_to_binary(wire(context, "body", inline(context, "body")))
        :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - 1))
        :ok = :gen_tcp.shutdown(client, :write)
        assert read_to_end(client) == ""
        refute_received :started
      end

      test "gets a verified body that came with a length", context do
        assert {200, _} = upload(context, "body", framing: :length)
        assert_received {:committed, "body", %{"content-length" => "4"}}
      end

      test "gets the next request on the same connection", context do
        client = connect(context.socket)

        for body <- ["one", "two"] do
          :ok = :gen_tcp.send(client, wire(context, body, []))
          assert {"HTTP/1.1 200" <> _, ""} = read_head(client)
          assert_received {:committed, ^body, _}
        end
      end

      test "lets a sender go on that waits for permission", context do
        client = connect(context.socket)

        for signed <- [[], inline(context, "body")] do
          opts = [headers: [{"expect", "100-continue"}]] ++ signed
          [head | body] = wire(context, "body", opts)
          :ok = :gen_tcp.send(client, head)
          assert {"HTTP/1.1 100" <> _, ""} = read_head(client)
          :ok = :gen_tcp.send(client, body)
          assert {"HTTP/1.1 200" <> _, _} = read_head(client)
          assert_received {:committed, "body", headers}
          refute is_map_key(headers, "expect")
        end
      end

      @tag :capture_log
      test "never starts for a body that cannot be stored", context do
        File.rmdir!(context.uploads)
        assert {503, error} = upload(context, :crypto.strong_rand_bytes(100_000))
        assert %{"code" => "storage_low", "retryable" => true} = error
        refute_received :started
        # A short one waits in memory.
        assert {200, _} = upload(context, :crypto.strong_rand_bytes(65_536))
        File.mkdir!(context.uploads)
      end
    end
  end

  test "a whole provider takes streamed bodies only with the option", context do
    opts = [routed: {CowboyBackend, self()}]
    provider = with_key(provider([], opts))
    assert refused(Map.merge(context, provider), "body", [])

    provider = with_key(provider([], [streamed_bodies: @room] ++ opts))
    before = File.ls!(provider.directory)
    assert {200, _} = upload(Map.merge(context, provider), "body")
    assert_received {:committed, "body", _}
    assert File.ls!(provider.directory) == before
  end

  @tag :capture_log
  test "all uploads together stay within the limit, and a receipt can still be written",
       context do
    opts = [routed: {CowboyBackend, self()}, streamed_bodies: 300_000]
    provider = with_key(provider([], opts))
    context = Map.merge(context, provider)
    submission = admitted(provider)
    full = :crypto.strong_rand_bytes(300_000)

    assert "HTTP/1.1 200" <> _ = exchange(context, 1, full, [])
    assert too_much(context, full <> "x")
    assert "HTTP/1.1 200" <> _ = exchange(context, 1, full, [])

    # An upload that has taken nearly all of the room and does not end.
    wire = IO.iodata_to_binary(routed(context, 1, full, []))
    client = connect(provider.socket)
    :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - 100))
    # Another upload meanwhile could take the room from it.
    eventually(fn -> staged(provider) > 290_000 end)
    assert too_much(context, :binary.copy("x", 65_537))
    # A body that waits in memory needs none of it.
    assert {200, _} = upload(context, :binary.copy("x", 65_536))
    assert {200, _} = upload(context, "body", inline(context, "body"))
    assert {200, _, %{"receipt" => %{"stage" => "completed"}}} = submit(provider, submission)

    # Its room comes back when its connection ends.
    :gen_tcp.close(client)
    eventually(fn -> match?({200, _}, upload(context, full)) end)
  end

  describe "the room of an upload" do
    @describetag :capture_log
    @size 300_000

    test "is free before its handler has the last byte", context do
      test = self()

      context =
        stepping(context, fn req ->
          {:ok, _, req} = :cowboy_req.read_body(req, %{length: :infinity})
          req = :cowboy_req.reply(200, req)
          send(test, {:answered, self()})
          # The client has its answer, and this request has not ended.
          receive do: (:end -> req)
        end)

      # Each needs all of the room. The connections stay open.
      requests =
        for sequence <- 1..3 do
          client = connect(context.socket)
          body = :crypto.strong_rand_bytes(@size)
          :ok = :gen_tcp.send(client, routed(context, sequence, body, []))
          assert {"HTTP/1.1 200" <> _, ""} = read_head(client)
          assert_receive {:answered, handler}, 5_000
          assert staged(context) == 0
          {client, handler}
        end

      for {client, handler} <- requests do
        assert Process.alive?(handler)
        send(handler, :end)
        assert read_to_end(client) == ""
      end

      assert staged(context) == 0
    end

    test "comes back exactly once, however its request ends", context do
      part = &({:more, _, _} = :cowboy_req.read_body(&1, %{length: 100_000}))
      all = &({:ok, <<_::binary-size(@size)>>, _} = :cowboy_req.read_body(&1, %{length: @size}))
      reply = &:cowboy_req.reply(200, &1)
      crash = fn _ -> exit(:crash) end
      wait = fn _ -> Process.sleep(:infinity) end

      cases = [
        # The name, what the handler reads, what is still taken then, and how it ends.
        {"nothing read, answered", [], @size, reply},
        {"nothing read, crashed", [], @size, crash},
        {"nothing read, connection closed", [], @size, wait},
        {"a part read, answered", [part], @size, reply},
        {"a part read, crashed", [part], @size, crash},
        {"a part read, connection closed", [part], @size, wait},
        {"all read, answered", [part, part, all_rest()], 0, reply},
        {"all read, crashed", [all], 0, crash},
        {"all read, connection closed", [all], 0, wait},
        # With a request that does not know that its body has been read.
        {"all read, asked again", [all, &({:ok, "", _} = :cowboy_req.read_body(&1))], 0, reply}
      ]

      for {name, reads, taken, finish} <- cases do
        test = self()

        context =
          stepping(context, fn req ->
            for read <- reads, do: read.(req)
            send(test, {:read, req.pid, self()})
            receive do: (:finish -> finish.(req))
          end)

        at_report(context)
        client = connect(context.socket)
        body = :crypto.strong_rand_bytes(@size)
        :ok = :gen_tcp.send(client, routed(context, 1, body, []))
        assert_receive {:read, connection, handler}, 5_000
        assert staged(context) == taken, name
        [connection, handler_ref] = Enum.map([connection, handler], &Process.monitor/1)
        send(handler, :finish)
        # Otherwise the request ends first. Cowboy keeps the connection after a crash.
        if finish != wait, do: assert_receive({:DOWN, ^handler_ref, _, _, _}, 5_000, name)
        :gen_tcp.close(client)
        assert_receive {:DOWN, ^connection, _, _, _}, 5_000, name
        assert staged(context) == 0, name
        # The outcome can have the room, also on a disk that this upload had filled.
        assert_receive {:reported, 0}, 5_000, name
        refute_received {:reported, _}, name
      end
    end

    test "is free for the outcome of one that never ended", context do
      context = stepping(context, fn _ -> flunk("the handler started") end)
      at_report(context)
      {client, _} = almost(context, 1)
      :ok = :gen_tcp.shutdown(client, :write)
      assert_receive {:reported, 0}, 5_000
      assert staged(context) == 0
    end
  end

  test "a file has no name while its body is still arriving", context do
    uploads = directory()
    socket = listener(routed: {CowboyBackend, self()}, uploads: {uploads, @room})
    body = :crypto.strong_rand_bytes(200_000)
    headers = [{"expect", "100-continue"}]
    [head | body] = wire(Map.put(context, :socket, socket), body, headers: headers)
    client = connect(socket)
    :ok = :gen_tcp.send(client, head)
    # The file is open before the sender may go on.
    assert {"HTTP/1.1 100" <> _, ""} = read_head(client)
    assert File.ls!(uploads) == []
    :ok = :gen_tcp.send(client, binary_part(IO.iodata_to_binary(body), 0, 150_000))
    refute_receive :started, 50
    assert File.ls!(uploads) == []
  end

  describe "the outcome of a request whose body" do
    setup context do
      # It has no operations, like a provider that only serves a native protocol.
      opts = [
        routed: {CowboyBackend, self()},
        streamed_bodies: 300_000,
        bundle: Bundle.routed(provider: "test-provider", version: "1.2.3"),
        handler: nil
      ]

      Map.merge(context, with_key(provider([], opts)))
    end

    @tag :capture_log
    test "is refused has the status that was sent", context do
      inline = inline(context, "body")

      cases = [
        # Another body than the signed one, and one without an assertion.
        {"bodY", inline, 403},
        {"body", [assertion: nil, record: "", framing: :length], 403},
        {"body", [assertion: nil, record: ""], 403},
        # Refused at the head, after the body, and for its size while it arrives.
        {"body", [key: nil], 403},
        {"body", [record: record(context, "upload-0000000002", "body")], 403},
        {:crypto.strong_rand_bytes(400_000), [], 503}
      ]

      for {{body, opts, status}, sequence} <- Enum.with_index(cases, 4211), reduce: context do
        context ->
          answer = exchange(context, sequence, body, opts)
          assert String.starts_with?(answer, "HTTP/1.1 #{status} ")
          ended(context, sequence, status)
      end

      refute_received :started
    end

    test "never ends has no status", context do
      wires = [
        # Everything but the last byte, inline and streamed.
        {inline(context, "body"), 1},
        {[], 1},
        # Not even the first byte of the body.
        {inline(context, "body"), 4}
      ]

      for {{opts, missing}, sequence} <- Enum.with_index(wires, 1), reduce: context do
        context ->
          wire = context |> routed(sequence, "body", opts) |> IO.iodata_to_binary()
          client = connect(context.socket)
          :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - missing))
          :ok = :gen_tcp.shutdown(client, :write)
          assert read_to_end(client) == ""
          ended(context, sequence, nil)
      end

      # A chunk that is none ends the connection too, without an answer.
      [head | _] = routed(context, 9, "", [])
      client = connect(context.socket)
      :ok = :gen_tcp.send(client, [head, "4\r\nbody\r\nnone\r\n"])
      assert read_to_end(client) == ""
      ended(context, 9, nil)
      refute_received :started
    end

    test "is refused needs an admission", context do
      log =
        capture_log(fn ->
          for sequence <- ["", "0", "-1", "+1", "01", "1, 2", "x", "9007199254740992"] do
            answer = exchange(context, sequence, "body", key: nil)
            assert "HTTP/1.1 403" <> _ = answer
            assert answer =~ "admission_required"
          end
        end)

      refute log =~ "9007199254740992"

      # The protocol's own paths have none, whatever a caller sends.
      opts = [path: "/provider/plans", record: ""]
      assert "HTTP/1.1 403" <> _ = exchange(context, 5, "body", opts)

      assert "HTTP/1.1 403" <> _ = exchange(context, 9_007_199_254_740_991, "body", key: nil)
      ended(context, 9_007_199_254_740_991, 403)
    end

    @tag :capture_log
    test "is refused at the head is not asked for", context do
      assert {403, "admission_required"} = ask(context, nil)
      put_reader(context, context.observer, nil)
      assert {503, "reader_key_unavailable"} = ask(context, 1)
      context = ended(context, 1, 503)

      {public, _} = SealReader.keypair()
      put_reader(context, context.observer, public)
      fill(context, 2)
      assert {503, "storage_low"} = ask(context, 3)

      assert staged(context) == 0
      refute_received :started
    end

    @tag :capture_log
    test "is refused after it arrived gives its room back", context do
      upload = almost(context, 1)
      put_reader(context, context.observer, nil)
      assert {503, "reader_key_unavailable"} = finish(upload)
      assert staged(context) == 0
      context = ended(context, 1, 503)

      {public, _} = SealReader.keypair()
      put_reader(context, context.observer, public)
      upload = almost(context, 2)
      fill(context, 3)
      assert {503, "storage_low"} = finish(upload)
      assert staged(context) == 0
      refute_received :started

      # Both outcomes are in the gap, and then uploads go on.
      change(context, "DROP TRIGGER full")
      assert {200, _} = upload(context, :crypto.strong_rand_bytes(100_000))
      {gap, _} = acknowledge_frame(context.observer)
      assert %{"type" => "gap", "first_sequence" => 2, "last_sequence" => 3, "count" => 2} = gap
    end
  end

  test "a large upload needs no room for sealed content, and a short one is served without",
       context do
    # Not even one byte fits when it is sealed.
    opts = [routed: {CowboyBackend, self()}, streamed_bodies: 300_000, content_limit: 1_000]
    context = Map.merge(context, with_key(provider([], opts)))
    large = :crypto.strong_rand_bytes(65_537)
    sha256 = Base.encode16(:crypto.hash(:sha256, large), case: :lower)

    cases = [
      {"body", %{"length" => 4, "omitted" => "over_limit"}},
      {large, %{"length" => 65_537, "sha256" => sha256}}
    ]

    for {{body, request}, sequence} <- Enum.with_index(cases, 1), reduce: context do
      context ->
        assert "HTTP/1.1 200" <> _ = exchange(context, sequence, body, [])
        assert_received {:committed, ^body, _}
        {record, observer} = acknowledge_frame(context.observer)
        assert %{"sequence" => ^sequence, "status" => 200, "request" => ^request} = record
        assert record["response"] == %{"length" => 0}
        %{context | observer: observer}
    end
  end

  test "a refusal is still sent when its outcome cannot be reported, and no body is logged",
       context do
    name = make_ref()
    provider = [outcomes: :no_such_store]
    socket = listener(name: name, routed: {CowboyBackend, self()}, provider: provider)
    context = Map.put(context, :socket, socket)
    # Without a store no change gets this far.
    opts = [method: "GET"] ++ inline(context, "secreT")
    wire = context |> routed(4211, "secret", opts) |> IO.iodata_to_binary()

    log =
      capture_log(fn ->
        client = connect(socket)
        :ok = :gen_tcp.send(client, wire)
        assert "HTTP/1.1 403" <> _ = read_to_end(client)
        # Here the state still has what arrived.
        client = connect(socket)
        :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - 1))
        :ok = :gen_tcp.shutdown(client, :write)
        assert read_to_end(client) == ""
        # This client ended its connection itself, and the SDK reports only after that.
        eventually(fn -> :ranch.procs(name, :connections) == [] end)
      end)

    assert [_, _, _] = String.split(log, "The outcome of request 4211 could not be reported.")
    refute log =~ "secre"
  end

  # The next record is this outcome and nothing else. Every connection has ended by now, and
  # the SDK reports before it ends one, so a second outcome would be the next record.
  defp ended(context, sequence, status) do
    {record, observer} = acknowledge_frame(context.observer)
    assert %{"type" => "outcome", "sequence" => ^sequence, "status" => ^status} = record
    assert %{"resource" => nil, "ended_at" => _, "id" => _} = record
    assert map_size(record) == 6
    %{context | observer: observer}
  end

  # A provider that ExOS has given a reader key.
  defp with_key(provider) do
    {%{"type" => "start"}, observer} = acknowledge_frame(observe(provider.socket))
    {public, _} = SealReader.keypair()
    put_reader(provider, observer, public)
    Map.merge(provider, %{observer: observer, admission: 1})
  end

  # Sends a request that the router admitted as `sequence`, and reads until the end.
  defp exchange(context, sequence, body, opts) do
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, routed(context, sequence, body, opts))
    read_to_end(client)
  end

  defp routed(context, sequence, body, opts) do
    admission = if sequence, do: [{"exos-journal-sequence", "#{sequence}"}], else: []
    wire(context, body, [headers: [{"connection", "close"} | admission]] ++ opts)
  end

  defp too_much(context, body) do
    case upload(context, body) do
      {503, %{"code" => "storage_low", "retryable" => true}} -> true
      {200, _} -> false
    end
  end

  # A provider with room for one upload of `@size`, whose handler is `run`.
  defp stepping(context, run) do
    opts = [routed: {StepBackend, run}, streamed_bodies: @size]
    Map.merge(context, with_key(provider([], opts)))
  end

  defp all_rest, do: &({:ok, _, _} = :cowboy_req.read_body(&1, %{length: :infinity}))

  # From now on the test gets what all uploads have on the disk whenever the store of the
  # outcomes is about to take one.
  defp at_report(provider) do
    report = fn
      test, {:in, {:"$gen_call", _, {:report, _}}}, _ ->
        send(test, {:reported, staged(provider)})
        test

      test, _, _ ->
        test
    end

    :ok = :sys.install(Server.outcomes(provider.name), {report, self()})
  end

  # What all uploads together have on the disk.
  defp staged(provider) do
    options = :ranch.get_protocol_options(Module.concat(provider.name, Listener))
    :atomics.get(options.cowboy.exos_uploads.staged, 1)
  end

  # Sends the head of an upload that waits for permission, and reads the refusal.
  defp ask(context, sequence) do
    admission = if sequence, do: [{"exos-journal-sequence", "#{sequence}"}], else: []
    [head | _] = wire(context, "body", headers: [{"expect", "100-continue"} | admission])
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, head)
    refusal(client)
  end

  # An upload on the disk of which only the last byte is missing.
  defp almost(context, sequence) do
    wire = context |> routed(sequence, :crypto.strong_rand_bytes(100_000), [])
    wire = IO.iodata_to_binary(wire)
    client = connect(context.socket)
    :ok = :gen_tcp.send(client, binary_part(wire, 0, byte_size(wire) - 1))
    eventually(fn -> staged(context) > 65_536 end)
    {client, binary_part(wire, byte_size(wire), -1)}
  end

  # The outcome is reported before the SDK ends the connection.
  defp finish({client, last}) do
    :ok = :gen_tcp.send(client, last)
    {status, error} = open_answer(client)
    assert read_to_end(client) == ""
    {status, error["code"]}
  end

  defp refusal(client) do
    {status, error} = answer(client)
    {status, error["code"]}
  end

  # Writes to the store fail as they do on a full disk. The outcome of `sequence` shows it.
  defp fill(provider, sequence) do
    change(
      provider,
      "CREATE TRIGGER full BEFORE INSERT ON outcomes BEGIN SELECT RAISE(ABORT, 'full'); END"
    )

    assert {:error, :not_stored} = Outcomes.report(Server.outcomes(provider.name), sequence, 200)
  end

  defp change(provider, sql) do
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(provider.directory, "outcomes.sqlite3"))
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
  end

  # Refused with core's form of the error, before any handler started.
  defp refused(context, body, opts) do
    {403, error} = upload(context, body, opts)

    assert error == %{
             "code" => "body_integrity",
             "message" => "the request body does not match the signed descriptor",
             "retryable" => false
           }

    refute_received :started
    true
  end

  defp upload(context, body, opts \\ []) do
    client = connect(context.socket)

    opts =
      if context[:admission],
        do: [headers: [{"exos-journal-sequence", "#{context.admission}"}]] ++ opts,
        else: opts

    :ok = :gen_tcp.send(client, wire(context, body, opts))
    answer(client)
  end

  defp answer(client) do
    answer = open_answer(client)
    :gen_tcp.close(client)
    answer
  end

  # The connection stays open.
  defp open_answer(client) do
    {"HTTP/1.1 " <> <<status::binary-size(3), _::binary>> = head, rest} = read_head(client)
    [size] = Regex.run(~r/content-length: (\d+)/, head, capture: :all_but_first)
    answer = read(client, rest, String.to_integer(size))
    {String.to_integer(status), answer != "" && Jason.decode!(answer)["error"]}
  end

  defp flush do
    receive do
      message -> [message | flush()]
    after
      0 -> []
    end
  end
end
