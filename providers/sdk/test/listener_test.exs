defmodule ExOS.Provider.ListenerTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import ExOS.Provider.Fixture
  alias ExOS.Provider.{Envelope, Listener}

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
end
