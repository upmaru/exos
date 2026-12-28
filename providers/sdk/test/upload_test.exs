defmodule ExOS.Provider.UploadTest do
  @moduledoc """
  Task 5.2 of `define-gateway-assertions`: a streamed body reaches a handler only after its
  end record has verified. Each case runs with a handler that reads through Cowboy and
  with one that reads through Plug. The sender and the backend are the test's own.
  """
  use ExUnit.Case, async: true
  import ExOS.Provider.Fixture
  import ExOS.Provider.UploadFixture

  @vector "../../../test/fixtures/gateway-assertion-v1.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  @limit 4_194_304
  @record_bytes 3_365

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

        socket = listener(routed: routed, uploads: uploads)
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
        <<_, changed::binary>> = body
        <<magic::binary-size(16), rest::binary>> = record
        <<length::64, digest::binary-size(32), signature::binary>> = rest
        <<first, others::binary>> = digest

        for {sent, record} <- [
              {<<0, changed::binary>>, record},
              {changed, record},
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

      test "still gets a body with a length as it is", context do
        inline = assertion(context, "upload-0000000001", %{"length" => 4, "sha256" => "00"})

        for assertion <- [nil, inline] do
          opts = [assertion: assertion, record: "", framing: :length]
          assert {200, _} = upload(context, "body", opts)
          assert_received {:committed, "body", _}
        end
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
        [head | body] = wire(context, "body", headers: [{"expect", "100-continue"}])
        :ok = :gen_tcp.send(client, head)
        assert {"HTTP/1.1 100" <> _, ""} = read_head(client)
        :ok = :gen_tcp.send(client, body)
        assert {"HTTP/1.1 200" <> _, _} = read_head(client)
        assert_received {:committed, "body", headers}
        refute is_map_key(headers, "expect")
      end

      @tag :capture_log
      test "never starts for a body that cannot be stored", context do
        File.rmdir!(context.uploads)
        assert {503, error} = upload(context, "body")
        assert %{"code" => "storage_low", "retryable" => true} = error
        refute_received :started
        File.mkdir!(context.uploads)
      end
    end
  end

  test "a whole provider takes streamed bodies only with the option", context do
    opts = [routed: {CowboyBackend, self()}]
    provider = provider([], opts)
    assert refused(Map.merge(context, provider), "body", [])

    provider = provider([], [streamed_bodies: true] ++ opts)
    before = File.ls!(provider.directory)
    assert {200, _} = upload(Map.merge(context, provider), "body")
    assert_received {:committed, "body", _}
    assert File.ls!(provider.directory) == before
  end

  test "a file has no name while its body is still arriving", context do
    uploads = directory()
    socket = listener(routed: {CowboyBackend, self()}, uploads: uploads)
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
    :ok = :gen_tcp.send(client, wire(context, body, opts))
    {"HTTP/1.1 " <> <<status::binary-size(3), _::binary>> = head, rest} = read_head(client)
    [size] = Regex.run(~r/content-length: (\d+)/, head, capture: :all_but_first)
    answer = read(client, rest, String.to_integer(size))
    :gen_tcp.close(client)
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
