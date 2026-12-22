defmodule ExOS.Web.GatewayChannelTest do
  use ExOS.DataCase

  import Ecto.Query, only: [from: 2]
  import Phoenix.ChannelTest

  alias ExOS.{Admission, Assertion, Executions, GatewayReadFixture, Journal, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.Entry
  alias ExOS.Web.GatewaySocket

  @endpoint ExOS.Web.Endpoint
  @topic "activity:exos-vz-1"
  @host "macus.internal"
  @uri "/socket/websocket?vsn=2.0.0"

  setup do
    GatewayReadFixture.install()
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
    defaults = %{
      "method" => "JOIN",
      "host" => @host,
      "path" => "/" <> @topic,
      "api_version" => "1",
      "scopes" => ["executions.read"]
    }

    %{"assertion" => Assertion.sign(claims(Map.merge(defaults, overrides)), private)}
  end

  defp resume(key, topic, cursor, extra \\ %{}) do
    key
    |> payload(Map.put(extra, "path", "/#{topic}?after=#{cursor}"))
    |> Map.put("after", cursor)
  end

  defp submit(key, principal \\ "owner") do
    step = %{
      "step_id" => "read",
      "operation_id" => "fixture.read",
      "contract_version" => "1",
      "input" => GatewayReadFixture.input()
    }

    body = %{"dispatch_id" => assertion_id(), "nonce" => nonce(), "steps" => [step]}
    bytes = Jason.encode!(body)
    headers = [{"content-type", "application/json"}]

    signed =
      claims(%{
        "method" => "POST",
        "host" => @host,
        "path" => "/executions",
        "principal" => principal,
        "api_version" => "1",
        "scopes" => GatewayReadFixture.scopes(),
        "headers_sha256" => Headers.sha256(headers),
        "body" => %{
          "length" => byte_size(bytes),
          "sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
        }
      })

    request = signed_request(signed, key, headers)
    {:ok, admission} = Admission.admit(request)
    {:ok, delivery} = Admission.deliver(request, admission.journal_sequence)
    {:ok, receipt} = Executions.submit(%{delivery | body: bytes}, body)
    receipt
  end

  defp start_gateway do
    path = Path.join(System.tmp_dir!(), "gateway-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)
    start_supervised!({Bandit, plug: @endpoint, ip: {:local, path}, port: 0, startup_log: false})
    path
  end

  test "an admitted upgrade works once over the Unix socket", %{request: request, sequence: seq} do
    path = start_gateway()
    assert upgrade(path, request.assertion, seq + 1) =~ "HTTP/1.1 401"
    assert upgrade(path, request.assertion, seq) =~ "HTTP/1.1 101"
    assert upgrade(path, request.assertion, seq) =~ "HTTP/1.1 401"
    assert Repo.aggregate(from(e in Entry, where: e.kind == "routed_request"), :count) == 1
  end

  defp upgrade(path, signed, seq) do
    {socket, response} = connect_gateway(path, signed, seq)
    :gen_tcp.close(socket)
    response
  end

  defp connect_gateway(path, signed, seq) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :line])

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
    {socket, response}
  end

  test "the signed Unix WebSocket replays and continues after a renewal", %{
    request: request,
    sequence: seq,
    private: key
  } do
    receipt = submit(key)
    cursor = receipt.journal_sequence - 1
    {ws, "HTTP/1.1 101" <> _} = connect_gateway(start_gateway(), request.assertion, seq)
    skip_headers(ws)
    :ok = :inet.setopts(ws, packet: :raw)
    send_frame(ws, "1", "phx_join", resume(key, @topic, cursor))
    assert [_, "1", @topic, "phx_reply", %{"status" => "ok"}] = frame(ws)
    assert_frame(ws, receipt, receipt.journal_sequence, "succeeded")

    send_frame(ws, "2", "renew", resume(key, @topic, cursor))
    assert [_, "2", @topic, "phx_reply", %{"status" => "ok"}] = frame(ws)
    next = submit(key)
    assert_frame(ws, next, next.journal_sequence - 2, "recorded")
    assert_frame(ws, next, next.journal_sequence - 1, "running")
    assert_frame(ws, next, next.journal_sequence, "succeeded")
    Application.delete_env(:exos, Executions)
    assert [_, _, @topic, "phx_close", _] = frame(ws)
    :gen_tcp.close(ws)
  end

  defp skip_headers(ws) do
    case :gen_tcp.recv(ws, 0, 2_000) do
      {:ok, "\r\n"} -> :ok
      {:ok, _} -> skip_headers(ws)
    end
  end

  # Phoenix V2 text frames. The ML-DSA-65 assertion always requires a
  # masked client frame with a 16-bit extended length.
  defp send_frame(ws, ref, event, payload) do
    data = Jason.encode!(["1", ref, @topic, event, payload])
    mask = :crypto.strong_rand_bytes(4)
    stream = :binary.copy(mask, div(byte_size(data) + 3, 4))
    masked = :crypto.exor(data, binary_part(stream, 0, byte_size(data)))
    :ok = :gen_tcp.send(ws, [<<0x81, 0xFE, byte_size(data)::16>>, mask, masked])
  end

  defp frame(ws) do
    {:ok, <<0x81, length>>} = :gen_tcp.recv(ws, 2, 2_000)

    size =
      if length == 126 do
        {:ok, <<extended::16>>} = :gen_tcp.recv(ws, 2, 2_000)
        extended
      else
        length
      end

    {:ok, bytes} = :gen_tcp.recv(ws, size, 2_000)
    Jason.decode!(bytes)
  end

  defp assert_frame(ws, receipt, sequence, stage) do
    assert [_, nil, @topic, "execution", event] = frame(ws)
    assert event == %{"execution_id" => receipt.id, "sequence" => sequence, "stage" => stage}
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
    receipt = submit(key)

    for topic <- ["executions:#{receipt.id}", "workloads:#{host_id()}"] do
      assert {:ok, _, _} = join(socket, topic, payload(key, %{"path" => "/" <> topic}))
    end

    for topic <- ["executions:1", "executions:#{UUIDv7.generate()}"] do
      assert {:error, %{"error" => %{"code" => "unknown_route"}}} =
               join(socket, topic, payload(key, %{"path" => "/" <> topic}))
    end
  end

  test "activity filters foreign executions and crosses invisible pages without leaking payloads",
       %{socket: socket, private: key} do
    grants = Application.fetch_env!(:exos, Executions)
    owner = Map.fetch!(grants, {"macus", "owner", host_id()})
    Application.put_env(:exos, Executions, Map.put(grants, {"macus", "other", host_id()}, owner))
    foreign = submit(key, "other")
    topic = "executions:" <> foreign.id

    assert {:error, %{"error" => %{"code" => "unknown_route"}}} =
             join(socket, topic, resume(key, topic, 0))

    for _ <- 1..65, do: assert({:ok, _} = Journal.append(%{kind: "unrelated"}))
    receipt = submit(key)
    assert {:ok, _, _} = join(socket, @topic, resume(key, @topic, 0))
    assert_progress(receipt)
    submit(key, "other")
    assert_progress(submit(key))
    refute_push "execution", _
  end

  test "the execution cursor is exclusive and restricted to the named receipt", %{
    socket: socket,
    private: key
  } do
    %{id: id, journal_sequence: last} = submit(key)
    topic = "executions:" <> id
    submit(key)
    cursor = last - 1
    assert {:ok, _, joined} = join(socket, topic, resume(key, topic, cursor))
    assert_push "execution", %{execution_id: ^id, stage: "succeeded", sequence: ^last}, 1_000
    ref = push(joined, "renew", resume(key, topic, cursor + 1))
    assert_reply ref, :error, %{"error" => %{"code" => "request_mismatch", "field" => "path"}}
    refute_push "execution", _, 300
  end

  test "a fresh renewal keeps the delivered position and cannot be replayed", %{
    socket: socket,
    private: key
  } do
    first = submit(key)
    params = resume(key, @topic, 0, %{"deadline" => now() + 1_000})
    assert {:ok, _, joined} = join(socket, @topic, params)
    assert_progress(first)
    renewal = resume(key, @topic, 0)
    ref = push(joined, "renew", renewal)
    assert_reply ref, :ok, %{}, 1_000
    ref = push(joined, "renew", renewal)
    assert_reply ref, :error, %{"error" => %{"code" => "assertion_replayed"}}, 1_000
    refute_push "execution", _, 1_100
    assert_progress(submit(key))
  end

  test "a stream needs the current API, signed read scope and own-history grant", %{
    socket: socket,
    private: key
  } do
    for overrides <- [%{"api_version" => "2"}, %{"scopes" => ["executions.submit"]}] do
      assert {:error, %{"error" => %{"code" => "unknown_route"}}} =
               join(socket, @topic, payload(key, overrides))
    end

    Application.delete_env(:exos, Executions)

    assert {:error, %{"error" => %{"code" => "unknown_route"}}} =
             join(socket, @topic, payload(key))
  end

  test "revocation suppresses already committed events awaiting delivery", %{
    socket: socket,
    private: key
  } do
    submit(key)
    assert {:ok, _, joined} = join(socket, @topic, payload(key))
    monitor = Process.monitor(joined.channel_pid)
    :ok = :sys.suspend(joined.channel_pid)

    try do
      submit(key)
      Application.delete_env(:exos, Executions)
    after
      :ok = :sys.resume(joined.channel_pid)
    end

    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500
    refute_push "execution", _
  end

  test "idle streams close on grant withdrawal or replacement of the signing key", %{
    socket: socket,
    private: key
  } do
    assert {:ok, _, joined} = join(socket, @topic, payload(key))
    monitor = Process.monitor(joined.channel_pid)
    Application.delete_env(:exos, Executions)
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500

    GatewayReadFixture.grant([])
    assert {:ok, _, joined} = join(socket, @topic, payload(key))
    monitor = Process.monitor(joined.channel_pid)
    {replacement, _} = keypair()
    :ok = Keys.put(seed(replacement))
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500
  end

  defp assert_progress(%{id: id, journal_sequence: last}) do
    for {stage, sequence} <- Enum.zip(~w(recorded running succeeded), (last - 2)..last) do
      assert_push "execution", event, 1_500
      assert event == %{execution_id: id, sequence: sequence, stage: stage}
    end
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
