defmodule ExOS.Kit.ListenerQualificationTest do
  @moduledoc """
  Tasks 1.3 and 2.9: one Cowboy listener on a Unix socket serves the provider protocol and
  the raw upgrades of both workload libraries, through the relay that records them. The
  backends are scripted sockets, so this is fixture evidence. It says nothing about a real
  Incus or Docker.
  """
  use ExUnit.Case, async: true
  import ExOS.Kit.Fixture
  import ExOS.Kit.UploadFixture, only: [inline: 2, key: 0, wire: 3]

  alias ExOS.Kit.{Bundle, Fixture}
  alias ExOS.SealReader
  alias Opsmaru.Containers.Docker.Capabilities
  alias Opsmaru.Containers.Nested.Target
  alias Opsmaru.Incus
  alias Opsmaru.Incus.Gateway

  defmodule IncusHost do
    @behaviour Opsmaru.Incus.Gateway.Host
    @impl true
    def ready?(_), do: true
    @impl true
    def authorize(_, _), do: {:ok, :grant}
    @impl true
    def valid?(_, :grant, _), do: true
  end

  defmodule DockerHost do
    @behaviour Opsmaru.Containers.Host
    @impl true
    def context(%{host_peer: context}), do: {:ok, context}
    @impl true
    def authorize(_, _), do: :allow
  end

  defmodule Dialer do
    @behaviour Opsmaru.Containers.Transport
    @behaviour Opsmaru.Containers.Transport.Stream
    alias Opsmaru.Containers.Transport

    @impl Transport
    def dial(_, path, _) do
      {:ok, %Transport.Stream{adapter: __MODULE__, handle: Fixture.connect(path)}}
    end

    @impl Transport.Stream
    def recv(socket, _, deadline) do
      case :gen_tcp.recv(socket, 0, max(deadline - System.monotonic_time(:millisecond), 1)) do
        {:error, :closed} -> :eof
        result -> result
      end
    end

    @impl Transport.Stream
    def send(socket, bytes, _), do: :gen_tcp.send(socket, bytes)
    @impl Transport.Stream
    def shutdown_write(socket, _), do: :gen_tcp.shutdown(socket, :write)
    @impl Transport.Stream
    def close(socket), do: :gen_tcp.close(socket)
  end

  # Every byte value, larger than one socket read, and not valid UTF-8.
  @upload :binary.copy(:binary.list_to_bin(Enum.to_list(0..255)), 2_048)
  @download :binary.copy(:binary.list_to_bin(Enum.to_list(255..0//-1)), 2_048)

  setup do
    directory = directory()
    [incus_path, docker_path] = for name <- ~w(incus docker), do: Path.join(directory, name)

    admission = start_supervised!({Gateway.Admission, max_exchanges: 8})

    gateway =
      Gateway.new!(
        connection: Incus.Connection.unix!(incus_path, owner: :fixture, project: "default"),
        host: IncusHost,
        admission: admission
      )

    docker =
      {Opsmaru.Containers.Docker.CowboyHandler,
       %{
         host: DockerHost,
         host_peer: docker_context(docker_path),
         fallback: {Plug.Cowboy.Handler, {Gateway.Plug, Gateway.Plug.init(gateway: gateway)}}
       }}

    provider =
      provider([],
        routed: {Gateway.CowboyHandler, %{gateway: gateway, fallback: docker}},
        streamed_bodies: 10_000_000,
        reports_only: &(&1.path == "/1.0/events"),
        bundle: Bundle.routed(provider: "test-provider", version: "1.2.3"),
        handler: nil
      )

    {%{"type" => "start"}, observer} = acknowledge_frame(observe(provider.socket))
    put_reader(provider, observer, elem(SealReader.keypair(), 0))

    Map.merge(provider, %{
      observer: observer,
      incus: listen(incus_path),
      docker: listen(docker_path)
    })
  end

  # The records of the one connection, which has ended.
  defp records(context) do
    {%{"event" => "opened"} = opened, observer} = acknowledge_frame(context.observer)
    {%{"event" => "closed"} = closed, _} = acknowledge_frame(observer)
    assert %{"type" => "stream", "sequence" => 1} = opened
    assert %{"type" => "stream", "sequence" => 1} = closed
    {opened, closed}
  end

  defp size(bytes) when byte_size(bytes) <= 65_536, do: %{"length" => byte_size(bytes)}

  defp size(bytes) do
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    %{"length" => byte_size(bytes), "sha256" => digest}
  end

  for {name, backend, method, target, protocol, answer} <- [
        {"an Incus SFTP upgrade", :incus, "GET", "/1.0/instances/web/sftp", "sftp",
         "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: sftp\r\n\r\n"},
        {"a Docker attach hijack", :docker, "POST",
         "/v1.51/containers/web/attach?stream=1&stdin=1&stdout=1", "tcp",
         "HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\n" <>
           "Connection: Upgrade\r\nUpgrade: tcp\r\n\r\n"}
      ] do
    @tag backend: backend, request: {method, target, protocol}, answer: answer
    test "#{name} relays raw bytes both ways and keeps half-close", context do
      {client, backend} = upgrade(context, "early client bytes", "early backend bytes")

      # Both sides sent bytes together with the handshake.
      {from_client, from_backend} =
        {read(backend.socket, backend.rest, 18), read(client.socket, client.rest, 19)}

      assert from_client == "early client bytes"
      assert from_backend == "early backend bytes"

      # The same listener still answers the provider protocol during the relay.
      assert {200, _, %{"status" => "ok"}} = request(context.socket, "GET", "/provider/health")

      # Full duplex: neither side reads before both have written.
      writers =
        for {socket, bytes} <- [{client.socket, @upload}, {backend.socket, @download}],
            do: Task.async(fn -> :gen_tcp.send(socket, bytes) end)

      reader = Task.async(fn -> read(backend.socket, "", byte_size(@upload)) end)
      assert read(client.socket, "", byte_size(@download)) == @download
      assert Task.await(reader) == @upload
      assert Task.await_many(writers) == [:ok, :ok]

      # The client ends its input. The backend sees that end, and its later output
      # still arrives.
      :ok = :gen_tcp.shutdown(client.socket, :write)
      assert read_to_end(backend.socket) == ""
      :ok = :gen_tcp.send(backend.socket, "after half-close")
      :gen_tcp.close(backend.socket)
      assert read_to_end(client.socket) == "after half-close"

      {opened, closed} = records(context)
      assert opened["kind"] == "transfer"
      assert closed["reason"] == "backend_closed"
      assert closed["received"] == size("early client bytes" <> @upload)
      assert closed["sent"] == size("early backend bytes" <> @download <> "after half-close")

      assert {200, _, _} = request(context.socket, "GET", "/provider/health")
    end

    @tag backend: backend, request: {method, target, protocol}, answer: answer
    test "#{name} keeps the client's stream open when the backend ends first", context do
      {client, backend} = upgrade(context, "", "")
      :ok = :gen_tcp.shutdown(backend.socket, :write)
      assert read_to_end(client.socket, client.rest) == ""
      :ok = :gen_tcp.send(client.socket, "still sending")
      assert read(backend.socket, backend.rest, 13) == "still sending"
      :gen_tcp.close(client.socket)
      {_, closed} = records(context)
      assert closed["reason"] == "backend_closed"
      assert {closed["received"], closed["sent"]} == {size("still sending"), size("")}
    end
  end

  test "without a reader key no backend sees an upgrade that can change something", context do
    put_reader(context, context.observer, nil)

    for {backend, target, protocol} <- [
          {context.incus, "/1.0/instances/web/sftp", "sftp"},
          {context.incus, "/1.0/operations/0197a3c0-0000-7000-8000-000000000001/websocket",
           "websocket"},
          {context.docker, "/v1.51/containers/web/attach/ws?stream=1", "websocket"},
          {context.docker, "/nobody/knows", "tcp"}
        ] do
      client = connect(context.socket)
      upgrade = [{"connection", "keep-alive, Upgrade"}, {"upgrade", protocol}]
      :ok = :gen_tcp.send(client, routed_head("GET", target, upgrade))
      answer = read_to_end(client)
      assert answer =~ "HTTP/1.1 503"
      assert answer =~ "reader_key_unavailable"
      assert {:error, :timeout} = :gen_tcp.accept(backend, 0)
    end
  end

  test "without a reader key the events of Incus are served, and stay open", context do
    put_reader(context, context.observer, nil)
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    {client, backend, ""} = websocket(context, "/1.0/events?type=lifecycle", key, "")
    :ok = :gen_tcp.send(backend, unmasked(0x81, "event"))
    assert {0x81, "event"} = frame(client)
    :gen_tcp.close(client)

    {opened, closed} = records(context)
    assert opened["kind"] == "reports"
    assert {closed["received"], closed["sent"]} == {size(""), size("event")}
  end

  test "an Incus terminal over a WebSocket relays frames both ways and the close", context do
    path = "/1.0/operations/0197a3c0-0000-7000-8000-000000000001/websocket?secret=abc"
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    first = unmasked(0x82, "prompt$")
    {client, backend, rest} = websocket(context, path, key, first)
    assert read(client, rest, 9) == IO.iodata_to_binary(first)

    passed =
      for size <- [2, 300_000, 60_000] do
        input = :crypto.strong_rand_bytes(size)
        :ok = :gen_tcp.send(client, masked(0x82, input))
        assert {0x82, ^input} = frame(backend)
        output = :crypto.strong_rand_bytes(size)
        :ok = :gen_tcp.send(backend, unmasked(0x82, output))
        assert {0x82, ^output} = message(client)
        {input, output}
      end

    assert_received {:pinged, "keepalive"}

    # The window's size goes as text on such a connection.
    resize = ~s({"command":"window-resize","args":{"width":"80","height":"24"}})
    :ok = :gen_tcp.send(client, masked(0x81, resize))
    assert {0x81, ^resize} = frame(backend)

    :ok = :gen_tcp.send(backend, unmasked(0x88, <<1000::16, "bye">>))
    assert {0x88, <<1000::16, "bye">>} = frame(client)
    # Cowboy closes the connection after its own close frame.
    assert read_to_end(client) == ""
    :gen_tcp.close(client)

    # The payload only, of binary and text messages. Neither the pings nor their answers.
    {inputs, outputs} = Enum.unzip(passed)
    {_, closed} = records(context)
    assert closed["reason"] == "backend_closed"
    assert closed["received"] == size(IO.iodata_to_binary([inputs, resize]))
    assert closed["sent"] == size(IO.iodata_to_binary(["prompt$", outputs]))
  end

  # The next message, as a WebSocket client reads it. The library pings its clients, also
  # between large messages, and closes the connection of one that stops answering.
  defp message(client) do
    case frame(client) do
      {0x89, payload} ->
        send(self(), {:pinged, payload})
        :ok = :gen_tcp.send(client, masked(0x8A, payload))
        message(client)

      message ->
        message
    end
  end

  # A client and a backend after the handshake, in which the client offers compression.
  defp websocket(context, path, key, first) do
    client = connect(context.socket)

    headers = [
      {"connection", "Upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-version", "13"},
      {"sec-websocket-key", key},
      {"sec-websocket-extensions", "permessage-deflate"}
    ]

    :ok = :gen_tcp.send(client, routed_head("GET", path, headers))
    backend = accept(context.incus)
    {head, ""} = read_head(backend)
    assert head =~ "GET " <> path
    [backend_key] = Regex.run(~r/sec-websocket-key: (.*)/i, head, capture: :all_but_first)

    :ok =
      :gen_tcp.send(backend, [
        "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\n",
        "sec-websocket-accept: #{accept_key(String.trim(backend_key))}\r\n\r\n",
        first
      ])

    {head, rest} = read_head(client)
    assert head =~ "HTTP/1.1 101"
    assert head =~ accept_key(key)
    refute String.downcase(head) =~ "permessage-deflate"
    {client, backend, rest}
  end

  defp accept_key(key),
    do: Base.encode64(:crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))

  defp routed_head(method, target, headers),
    do: head(method, target, [{"exos-journal-sequence", "1"} | headers])

  test "an Incus image import relays the verified body without its record", context do
    client = connect(context.socket)
    image = :crypto.strong_rand_bytes(4_194_305)
    headers = [{"exos-journal-sequence", "1"}]
    upload = wire(key(), image, path: "/1.0/images", headers: headers)
    sender = Task.async(fn -> :gen_tcp.send(client, upload) end)

    backend = accept(context.incus)
    {head, rest} = read_head(backend)
    assert head =~ "POST /1.0/images"
    assert String.downcase(head) =~ "content-length: 4194305"
    refute String.downcase(head) =~ "transfer-encoding"
    refute head =~ "exos-gateway-key"
    assert read(backend, rest, 4_194_305) == image
    assert Task.await(sender) == :ok

    :ok = :gen_tcp.send(backend, "HTTP/1.1 202 Accepted\r\ncontent-length: 2\r\n\r\n{}")
    assert {"HTTP/1.1 202" <> _, _} = read_head(client)
    # Neither the record nor anything else follows.
    assert {:error, _} = :gen_tcp.recv(backend, 0, 100)
  end

  for kind <- [:streamed, :inline] do
    test "a Docker exec reads a verified #{kind} body and then relays raw bytes", context do
      docker_exec(context, unquote(kind))
    end
  end

  defp docker_exec(context, kind) do
    client = connect(context.socket)
    key = key()

    upgrade = [
      {"connection", "Upgrade"},
      {"upgrade", "tcp"},
      {"content-type", "application/json"},
      {"exos-journal-sequence", "1"}
    ]

    body = ~s({"Detach":false,"Tty":true})
    signed = if kind == :inline, do: inline(key, body), else: []
    upload = wire(key, body, [path: "/v1.51/exec/web/start", headers: upgrade] ++ signed)
    :ok = :gen_tcp.send(client, [upload, "early client bytes"])

    backend = accept(context.docker)
    {_, rest} = read_head(backend)
    assert read(backend, rest, byte_size(body)) == body

    :ok =
      :gen_tcp.send(backend, [
        "HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\n",
        "Connection: Upgrade\r\nUpgrade: tcp\r\n\r\n"
      ])

    assert {"HTTP/1.1 101" <> _, ""} = read_head(client)
    assert read(backend, "", 18) == "early client bytes"
    :ok = :gen_tcp.send(backend, "output")
    assert read(client, "", 6) == "output"
    :gen_tcp.close(client)
    assert read_to_end(backend) == ""
    :gen_tcp.close(backend)
    {opened, closed} = records(context)
    assert closed["reason"] == "client_closed"
    assert %{"length" => 27, "content" => %{"sealed" => _}} = opened["request"]
    assert {closed["received"], closed["sent"]} == {size("early client bytes"), size("output")}
  end

  defp upgrade(context, client_bytes, backend_bytes) do
    {method, target, protocol} = context.request
    client = connect(context.socket)

    :ok =
      :gen_tcp.send(client, [
        routed_head(method, target, [{"connection", "Upgrade"}, {"upgrade", protocol}]),
        client_bytes
      ])

    backend = accept(context[context.backend])
    {_, rest} = read_head(backend)
    :ok = :gen_tcp.send(backend, [context.answer, backend_bytes])
    {head, client_rest} = read_head(client)
    assert head =~ "HTTP/1.1 101"
    {%{socket: client, rest: client_rest}, %{socket: backend, rest: rest}}
  end

  defp docker_context(path) do
    client = %Incus{
      connection: Incus.Connection.unix!("/unused", owner: :fixture, project: "fixture"),
      context: Incus.Context.new!(owner: :fixture, identity: :host, ready?: fn -> true end),
      server: nil
    }

    target = %Target{client: client, instance: "engine"}

    %Opsmaru.Containers.Context{
      identity: :fixture,
      target: target,
      dialer: {Dialer, path},
      ready?: true,
      capabilities: %Capabilities{
        target: target,
        minimum: "1.40",
        maximum: "1.57",
        expires_at: System.monotonic_time(:millisecond) + 60_000
      }
    }
  end
end
