defmodule ExOS.Web.GatewayChannelTest do
  use ExOS.DataCase

  import Ecto.Query, only: [from: 2]
  import Phoenix.ChannelTest

  alias ExOS.{Admission, Assertion, Journal, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.Entry
  alias ExOS.Web.GatewaySocket

  @endpoint ExOS.Web.Endpoint
  @topic "activity:exos-vz-1"
  @host "macus.internal"
  @uri "/socket/websocket?vsn=2.0.0"

  setup do
    {public, private} = keypair()
    :ok = Keys.put(seed(public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)

    headers = [{"upgrade", "websocket"}]

    upgrade =
      claims(%{"host" => @host, "path" => @uri, "headers_sha256" => Headers.sha256(headers)})

    request = signed_request(upgrade, private, headers)
    {:ok, admitted} = Admission.admit(request)
    socket = socket(GatewaySocket, nil, %{upgrade: admitted.assertion})
    {:ok, private: private, socket: socket, request: request, sequence: admitted.journal_sequence}
  end

  defp payload(private, overrides \\ %{}) do
    defaults = %{"method" => "JOIN", "host" => @host, "path" => "/" <> @topic}
    %{"assertion" => Assertion.sign(claims(Map.merge(defaults, overrides)), private)}
  end

  test "an admitted upgrade works once over the Unix socket", %{request: request, sequence: seq} do
    path = Path.join(System.tmp_dir!(), "gateway-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)
    start_supervised!({Bandit, plug: @endpoint, ip: {:local, path}, port: 0, startup_log: false})

    assert upgrade(path, request.assertion, seq + 1) =~ "HTTP/1.1 401"
    assert upgrade(path, request.assertion, seq) =~ "HTTP/1.1 101"
    assert upgrade(path, request.assertion, seq) =~ "HTTP/1.1 401"
    assert Repo.aggregate(from(e in Entry, where: e.kind == "routed_request"), :count) == 1
  end

  defp upgrade(path, signed, seq) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])

    request = [
      "GET #{@uri} HTTP/1.1",
      "Host: #{@host}",
      "Connection: Upgrade",
      "Upgrade: websocket",
      "Sec-WebSocket-Version: 13",
      "Sec-WebSocket-Key: #{Base.encode64(:crypto.strong_rand_bytes(16))}",
      "exos-assertion: #{signed}",
      "exos-journal-sequence: #{seq}",
      "",
      ""
    ]

    :ok = :gen_tcp.send(socket, Enum.join(request, "\r\n"))
    {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
    :gen_tcp.close(socket)
    response
  end

  test "an unadmitted request or a signed substitution cannot consume an upgrade", %{
    request: request,
    sequence: seq,
    private: private
  } do
    {:ok, %{payload: bytes}} = Assertion.decode(request.assertion)
    changed = bytes |> Jason.decode!() |> Map.put("principal", "other") |> Assertion.sign(private)

    assert {:error, %{code: :assertion_replayed}} =
             Admission.deliver(%{request | assertion: changed}, seq)

    assert {:ok, _} = Admission.deliver(request, seq)
    assert {:error, %{code: :assertion_replayed}} = Admission.deliver(request, seq)
  end

  test "join binds the topic and cursor before claiming the ID", %{socket: socket, private: key} do
    signed = payload(key, %{"path" => "/#{@topic}?after=17"})
    params = Map.put(signed, "after", 17)

    for {topic, wrong} <- [
          {"activity:other", params},
          {@topic, signed},
          {@topic, %{params | "after" => 18}}
        ] do
      assert {:error, %{"error" => %{"code" => "request_mismatch", "field" => "path"}}} =
               join(socket, topic, wrong)
    end

    assert {:ok, _, joined} = join(socket, @topic, params)
    assert joined.assigns.cursor == 17

    assert {:error, %{"error" => %{"code" => "assertion_replayed"}}} =
             join(socket, @topic, params)

    assert [_, entry] =
             Repo.all(from(e in Entry, where: e.kind == "routed_request", order_by: e.sequence))

    assert %{
             "route" => "context:activity",
             "method" => "JOIN",
             "path" => "/activity:exos-vz-1?after=17"
           } = Journal.metadata(entry)

    assert {:ok, 4} = Journal.verify_chain()
  end

  test "each join must match the socket and have no headers or body", %{
    socket: socket,
    private: key
  } do
    for {field, value} <- [
          {"method", "GET"},
          {"principal", "other"},
          {"host", "incus.macus.internal"},
          {"generation", 3},
          {"headers_sha256", Headers.sha256([{"range", "bytes=0-"}])},
          {"body", %{"streamed" => true}},
          {"body", %{"length" => 0, "sha256" => String.duplicate("0", 64)}}
        ] do
      assert {:error, %{"error" => %{"code" => "request_mismatch"}}} =
               join(socket, @topic, payload(key, %{field => value}))
    end

    assert {:error, %{"error" => %{"code" => "wrong_target"}}} =
             join(socket, "activity:other", payload(key, %{"path" => "/activity:other"}))

    assert {:error, %{"error" => %{"code" => "assertion_missing"}}} = join(socket, @topic, %{})
    {_, other} = keypair()

    assert {:error, %{"error" => %{"code" => "signature_invalid"}}} =
             join(socket, @topic, payload(other))

    assert Repo.aggregate(from(e in Entry, where: e.kind == "routed_request"), :count) == 1
  end

  test "execution and workload topics require a canonical ID or a bound target", %{
    socket: socket,
    private: key
  } do
    for topic <- ["executions:#{UUIDv7.generate()}", "workloads:#{host_id()}"] do
      assert {:ok, _, _} = join(socket, topic, payload(key, %{"path" => "/" <> topic}))
    end

    assert {:error, %{"error" => %{"code" => "unknown_route"}}} =
             join(socket, "executions:1", payload(key, %{"path" => "/executions:1"}))
  end

  test "a join cannot start inside the post-deadline skew window", %{socket: socket, private: key} do
    params = payload(key, %{"issued_at" => now() - 2_000, "deadline" => now() - 1_000})
    assert {:error, %{"error" => %{"code" => "assertion_expired"}}} = join(socket, @topic, params)
  end

  test "a channel closes at its deadline without a valid renewal", %{socket: socket, private: key} do
    params = payload(key, %{"deadline" => now() + 400})
    assert {:ok, _, joined} = join(socket, @topic, params)
    monitor = Process.monitor(joined.channel_pid)
    ref = push(joined, "renew", params)
    assert_reply ref, :error, %{"error" => %{"code" => "assertion_replayed"}}
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500
  end

  test "renewal needs a fresh assertion and replaces the original timer", %{
    socket: socket,
    private: key
  } do
    assert {:ok, _, joined} = join(socket, @topic, payload(key, %{"deadline" => now() + 500}))
    monitor = Process.monitor(joined.channel_pid)
    ref = push(joined, "renew", payload(key, %{"deadline" => now() + 1_000}))
    assert_reply ref, :ok
    send(joined.channel_pid, {:timeout, joined.assigns.timer, :expire})
    refute_receive {:DOWN, ^monitor, :process, _, _}, 600
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_200
  end
end
