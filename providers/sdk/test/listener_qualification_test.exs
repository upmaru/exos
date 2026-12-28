defmodule ExOS.Provider.ListenerQualificationTest do
  @moduledoc """
  Task 1.3: one Cowboy listener on a Unix socket serves the provider protocol and
  the raw upgrades of both workload libraries. The backends are scripted sockets, so
  this is fixture evidence. It says nothing about a real Incus or Docker.
  """
  use ExUnit.Case, async: true
  import ExOS.Provider.Fixture
  import ExOS.Provider.UploadFixture, only: [inline: 2, key: 0, wire: 3]

  alias ExOS.Provider.Fixture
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

    socket =
      listener(
        routed: {Gateway.CowboyHandler, %{gateway: gateway, fallback: docker}},
        uploads: {directory(), 10_000_000}
      )

    %{socket: socket, incus: listen(incus_path), docker: listen(docker_path)}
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

      assert {200, _, _} = request(context.socket, "GET", "/provider/health")
    end

    @tag backend: backend, request: {method, target, protocol}, answer: answer
    test "#{name} keeps the client's stream open when the backend ends first", context do
      {client, backend} = upgrade(context, "", "")
      :ok = :gen_tcp.shutdown(backend.socket, :write)
      assert read_to_end(client.socket, client.rest) == ""
      :ok = :gen_tcp.send(client.socket, "still sending")
      assert read(backend.socket, backend.rest, 13) == "still sending"
    end
  end

  test "an Incus terminal over a WebSocket relays frames both ways and the close", context do
    client = connect(context.socket)
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    headers = [
      {"connection", "Upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-version", "13"},
      {"sec-websocket-key", key},
      {"sec-websocket-extensions", "permessage-deflate"}
    ]

    path = "/1.0/operations/0197a3c0-0000-7000-8000-000000000001/websocket?secret=abc"
    :ok = :gen_tcp.send(client, head("GET", path, headers))
    backend = accept(context.incus)
    {head, ""} = read_head(backend)
    assert head =~ "GET " <> path
    [backend_key] = Regex.run(~r/sec-websocket-key: (.*)/i, head, capture: :all_but_first)
    accept = accept_key(String.trim(backend_key))

    :ok =
      :gen_tcp.send(backend, [
        "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\n",
        "sec-websocket-accept: #{accept}\r\n\r\n",
        <<0x82, 7, "prompt$">>
      ])

    {head, rest} = read_head(client)
    assert head =~ "HTTP/1.1 101"
    assert head =~ accept_key(key)
    refute String.downcase(head) =~ "permessage-deflate"
    assert read(client, rest, 9) == <<0x82, 7, "prompt$">>

    for size <- [2, 60_000, 300_000] do
      input = :crypto.strong_rand_bytes(size)
      :ok = :gen_tcp.send(client, masked(0x82, input))
      assert {0x82, ^input} = frame(backend)
      output = :crypto.strong_rand_bytes(size)
      :ok = :gen_tcp.send(backend, unmasked(0x82, output))
      assert {0x82, ^output} = frame(client)
    end

    # The window's size goes as text on such a connection.
    resize = ~s({"command":"window-resize","args":{"width":"80","height":"24"}})
    :ok = :gen_tcp.send(client, masked(0x81, resize))
    assert {0x81, ^resize} = frame(backend)

    :ok = :gen_tcp.send(backend, unmasked(0x88, <<1000::16, "bye">>))
    assert {0x88, <<1000::16, "bye">>} = frame(client)
    # Cowboy closes the connection after its own close frame.
    assert read_to_end(client) == ""
  end

  defp accept_key(key),
    do: Base.encode64(:crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))

  defp masked(first, payload) do
    mask = :crypto.strong_rand_bytes(4)
    pad = binary_part(:binary.copy(mask, div(byte_size(payload), 4) + 1), 0, byte_size(payload))
    [first, <<1::1, size(payload)::bitstring>>, mask, :crypto.exor(payload, pad)]
  end

  defp unmasked(first, payload), do: [first, <<0::1, size(payload)::bitstring>>, payload]

  defp size(payload) do
    case byte_size(payload) do
      size when size < 126 -> <<size::7>>
      size when size < 65_536 -> <<126::7, size::16>>
      size -> <<127::7, size::64>>
    end
  end

  # One whole message, which a side may have split into frames.
  defp frame(socket) do
    <<fin::1, _::3, code::4, masked::1, size::7>> = exactly(socket, 2)

    size =
      case size do
        126 -> socket |> exactly(2) |> :binary.decode_unsigned()
        127 -> socket |> exactly(8) |> :binary.decode_unsigned()
        size -> size
      end

    mask = if masked == 1, do: exactly(socket, 4), else: <<0::32>>
    payload = if size > 0, do: exactly(socket, size), else: ""
    pad = binary_part(:binary.copy(mask, div(size, 4) + 1), 0, size)
    payload = :crypto.exor(payload, pad)
    if fin == 1, do: {0x80 + code, payload}, else: flunk("a split message")
  end

  defp exactly(socket, size) do
    {:ok, bytes} = :gen_tcp.recv(socket, size, 5_000)
    bytes
  end

  test "an Incus image import relays the verified body without its record", context do
    client = connect(context.socket)
    image = :crypto.strong_rand_bytes(4_194_305)
    upload = wire(key(), image, path: "/1.0/images")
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
      {"content-type", "application/json"}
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
  end

  defp upgrade(context, client_bytes, backend_bytes) do
    {method, target, protocol} = context.request
    client = connect(context.socket)

    :ok =
      :gen_tcp.send(client, [
        head(method, target, [{"connection", "Upgrade"}, {"upgrade", protocol}]),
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
