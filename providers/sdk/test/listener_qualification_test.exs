defmodule ExOS.Provider.ListenerQualificationTest do
  @moduledoc """
  Task 1.3: one Cowboy listener on a Unix socket serves the provider protocol and
  the raw upgrades of both workload libraries. The backends are scripted sockets, so
  this is fixture evidence. It says nothing about a real Incus or Docker.
  """
  use ExUnit.Case, async: true
  import ExOS.Provider.Fixture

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
         fallback: {ExOS.Provider.NotFound, []}
       }}

    socket =
      listener(routed: {Gateway.CowboyHandler, %{gateway: gateway, fallback: docker}})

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
