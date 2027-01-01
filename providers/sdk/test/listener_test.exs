defmodule ExOS.ProviderKit.ListenerTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import ExOS.ProviderKit.Fixture
  alias ExOS.ProviderKit.{Envelope, Listener}

  @vector Path.expand("../../../test/fixtures/gateway-assertion-v1.json", __DIR__)

  defmodule Digest do
    @moduledoc false
    def init(req, state) do
      digest = :crypto.hash(:sha256, :cowboy_req.header("exos-assertion", req))
      {:ok, :cowboy_req.reply(200, %{"digest" => Base.encode16(digest)}, req), state}
    end
  end

  test "a user who is not listed is refused, and only the user is recorded" do
    socket = listener(peers: [uid() + 1])

    log =
      capture_log(fn ->
        client = connect(socket)
        :gen_tcp.send(client, head("GET", "/provider/secret-in-path", envelope()))
        answer = read_to_end(client)
        assert answer =~ "HTTP/1.1 403 Forbidden"
        assert answer =~ ~s("kind":"peer_refused")
      end)

    assert log =~ "Refused a local peer on the provider socket: #{uid()}"
    refute log =~ "secret-in-path"
  end

  test "the socket is open to its owner and group only" do
    assert Bitwise.band(File.stat!(listener([])).mode, 0o777) == 0o660
  end

  test "paths outside the provider protocol are not served without a routed handler" do
    assert {404, _, nil} = request(listener([]), "GET", "/1.0/instances")
  end

  test "a stale socket is replaced, a served one and any other file are kept" do
    path = Path.join(directory(), "http.sock")
    opts = [socket: path, name: make_ref(), peers: [uid()], provider: []]

    :gen_tcp.close(listen(path))
    assert {:ok, pid} = Listener.start_link(opts)
    assert {:error, {:socket_in_use, ^path}} = Listener.start_link(opts)
    assert {200, _, _} = request(path, "GET", "/provider/health")
    Supervisor.stop(pid)

    File.rm(path)
    File.write!(path, "data")
    assert {:error, {:not_a_socket, ^path}} = Listener.start_link(opts)
    assert File.read!(path) == "data"
  end

  test "Cowboy keeps a connection for as long as a deadline can last" do
    name = make_ref()
    listener(name: name)
    %{cowboy: cowboy} = :ranch.get_protocol_options(name)
    assert cowboy.idle_timeout > Envelope.longest()
    assert cowboy.inactivity_timeout > Envelope.longest()
    assert cowboy.invalid_response_headers == :error_terminate
  end

  describe "a routed request" do
    setup do
      %{socket: listener(routed: {Digest, []})}
    end

    # Cowboy checks a value's length only while its end has not arrived, so what it
    # accepts depends on how the bytes come in.
    test "brings any assertion that core accepts, however the bytes are split", %{socket: socket} do
      vector = @vector |> File.read!() |> Jason.decode!()
      ["v1", _, signature] = String.split(vector["assertion"], ".")
      # The vector is for a streamed body, which this request does not have.
      empty = Base.encode16(:crypto.hash(:sha256, ""), case: :lower)
      inline = ~s("length":0,"sha256":"#{empty}")
      claims = String.replace(vector["canonical_payload"], ~s("streamed":true), inline)
      signed = "v1.#{Base.url_encode64(claims, padding: false)}.#{signature}"
      # The ML-DSA signature alone is longer than Cowboy's default.
      assert byte_size(signed) > 4_096

      for assertion <- [signed, String.duplicate("a", 20_480)],
          before <- [0, 1_000, 3_000, 3_900] do
        bytes = routed(assertion, before)

        # The last split falls between the CR and the LF after the assertion.
        for sizes <- [
              [],
              List.duplicate(500, 60),
              List.duplicate(4_096, 7),
              [byte_size(bytes) - 3]
            ] do
          assert {200, digest} = exchange(socket, bytes, sizes)
          assert digest == Base.encode16(:crypto.hash(:sha256, assertion))
        end
      end
    end

    test "is refused when its assertion is far too large", %{socket: socket} do
      for sizes <- [[], List.duplicate(4_096, 10)] do
        assert {431, nil} = exchange(socket, routed(String.duplicate("a", 40_000), 0), sizes)
      end
    end

    test "may have the longest path that core accepts", %{socket: socket} do
      for sizes <- [[], List.duplicate(4_096, 3)] do
        assert {200, _} = exchange(socket, routed("a", 0, path(8_192)), sizes)
        assert {414, nil} = exchange(socket, routed("a", 0, path(20_000)), sizes)
      end
    end

    defp path(size), do: "/" <> String.duplicate("p", size - 1)

    defp routed(assertion, before, path \\ "/info") do
      padding = {"x-before", String.duplicate("b", before)}
      # As long as the public key that the router adds for a streamed body.
      key = {"exos-gateway-key", String.duplicate("k", 2_603)}
      IO.iodata_to_binary(head("GET", path, [padding, key, {"exos-assertion", assertion}]))
    end

    # Sends pieces of these sizes and then the rest, each on its own.
    defp exchange(path, bytes, sizes) do
      socket = connect(path)
      send_pieces(socket, bytes, sizes)
      {"HTTP/1.1 " <> <<status::binary-size(3), _::binary>> = head, _} = read_head(socket)
      :gen_tcp.close(socket)
      digest = Regex.run(~r/^digest: (\w+)/m, head, capture: :all_but_first)
      {String.to_integer(status), digest && hd(digest)}
    end

    defp send_pieces(socket, bytes, [size | sizes]) when byte_size(bytes) > size do
      <<piece::binary-size(size), rest::binary>> = bytes

      # The listener may refuse before it has everything.
      with :ok <- :gen_tcp.send(socket, piece) do
        Process.sleep(1)
        send_pieces(socket, rest, sizes)
      end
    end

    defp send_pieces(socket, bytes, _), do: :gen_tcp.send(socket, bytes)
  end
end
