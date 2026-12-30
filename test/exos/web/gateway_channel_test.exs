defmodule ExOS.Web.GatewayChannelTest do
  use ExOS.DataCase

  import Ecto.Query, only: [from: 2]

  import ExOS.JournalFixtures,
    only: [cut!: 4, drop_contents: 0, execution_in: 2, expire_claims: 0, tip: 0]

  import Phoenix.ChannelTest

  alias ExOS.{Admission, Assertion, Dispatcher, Executions, GatewayReadFixture, Journal, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approvals, Audit, Registry}
  alias ExOS.Executions.Events
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Entry, Reader, Replay}
  alias ExOS.Web.GatewaySocket

  defmodule Remove do
    @moduledoc "A destructive operation, which only runs after an approval."
    @behaviour ExOS.Capability

    @impl true
    def descriptor do
      Map.merge(GatewayReadFixture.descriptor(), %{
        operation_id: "fixture.remove",
        effects: :destructive,
        approval: :required,
        idempotent: false,
        rollback: :unsupported
      })
    end

    @impl true
    def execute(_, _), do: {:ok, %{"value" => "removed"}}
  end

  defmodule Withdraw do
    @moduledoc "Encodes like the test socket and withdraws the operator grant after one push."
    alias Phoenix.ChannelTest.NoopSerializer
    alias Phoenix.Socket.Message

    def encode!(%Message{event: "execution"} = message) do
      Application.put_env(:exos, ExOS.Capability.Audit, %{})
      NoopSerializer.encode!(message)
    end

    def encode!(message), do: NoopSerializer.encode!(message)
  end

  defmodule Close do
    @moduledoc "Encodes like the test socket and runs the channel's `:close` once, at an approval."
    alias Phoenix.ChannelTest.NoopSerializer
    alias Phoenix.Socket.Message

    def encode!(%Message{event: "approval"} = message) do
      if close = Process.delete(:close), do: close.()
      NoopSerializer.encode!(message)
    end

    def encode!(message), do: NoopSerializer.encode!(message)
  end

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

    assert_reply ref,
                 :error,
                 %{"error" => %{"code" => "request_mismatch", "field" => "path"}},
                 1_000

    refute_push "execution", _, 300
  end

  # As retention would, once a gateway could acknowledge it. Every receipt has ended.
  defp cut(key, through) do
    drop_contents()
    expire_claims()
    %{manifest: %{"sequence" => ^through}} = cut!(host_id(), keypair(), key, through)
    :ok
  end

  defp allow(principal) do
    grants = Application.fetch_env!(:exos, Executions)
    owner = Map.fetch!(grants, {"macus", "owner", host_id()})

    Application.put_env(
      :exos,
      Executions,
      Map.put(grants, {"macus", principal, host_id()}, owner)
    )
  end

  defp count(kind), do: Repo.aggregate(from(e in Entry, where: e.kind == ^kind), :count)

  defp gap(through) do
    %{
      "error" => %{
        "code" => "activity_gap",
        "message" => "entries after the cursor were removed",
        "retryable" => false,
        "pruned_through" => through
      }
    }
  end

  test "a join below a cut is refused before any event, and one at or above it is not", %{
    socket: socket,
    private: key
  } do
    %{journal_sequence: through} = submit(key)
    kept = submit(key)
    cut(key, through)
    refusals = count("refusal")

    for cursor <- [0, through - 1] do
      assert join(socket, @topic, resume(key, @topic, cursor)) == {:error, gap(through)}
    end

    assert count("refusal") == refusals + 2
    refute_push "execution", _, 300

    # From the first entry of the retained execution as well as from the cut itself.
    for cursor <- [through, through + 1] do
      assert {:ok, _, joined} = join(socket, @topic, resume(key, @topic, cursor))
      assert_progress(kept)
      refute_push "gap", _, 50
      Process.unlink(joined.channel_pid)
      ref = leave(joined)
      assert_reply ref, :ok, %{}, 1_000
    end

    # One execution is removed as a whole or not at all, so its stream is complete.
    topic = "executions:" <> kept.id
    assert {:ok, _, _} = join(socket, topic, resume(key, topic, 0))
    assert_progress(kept)
  end

  test "a cut that overtakes a joined stream closes it before any later event", %{
    socket: socket,
    private: key
  } do
    submit(key)
    assert {:ok, _, joined} = join(socket, @topic, payload(key))
    monitor = Process.monitor(joined.channel_pid)
    :ok = :sys.suspend(joined.channel_pid)

    through =
      try do
        # The next page is due, but the cut removes its start first.
        %{journal_sequence: through} = submit(key)
        submit(key)
        cut(key, through)
        through
      after
        :ok = :sys.resume(joined.channel_pid)
      end

    assert_push "gap", payload, 1_500
    assert payload == gap(through)
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500
    refute_push "execution", _, 300
    refute_push "gap", _, 50
  end

  test "a gap is not sent once read access is withdrawn", %{socket: socket, private: key} do
    assert {:ok, _, joined} = join(socket, @topic, payload(key))
    monitor = Process.monitor(joined.channel_pid)
    :ok = :sys.suspend(joined.channel_pid)
    cut(key, submit(key).journal_sequence)

    # Withdraw it between the check of the page and the push: when the cut is read.
    withdraw = fn _, _, %{source: source}, _ ->
      if source == "journal_cuts" and self() == joined.channel_pid,
        do: Application.delete_env(:exos, Executions)
    end

    :ok = :telemetry.attach("withdraw", [:ex_os, :repo, :query], withdraw, nil)
    on_exit(fn -> :telemetry.detach("withdraw") end)
    :ok = :sys.resume(joined.channel_pid)

    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500
    assert Application.fetch_env(:exos, Executions) == :error
    refute_push "gap", _, 50
  end

  test "a join that cannot read the cut is refused with a retryable error", %{
    socket: socket,
    private: key
  } do
    Repo.query!("ALTER TABLE journal_cuts RENAME TO unreadable_cuts")

    assert {:error, %{"error" => %{"code" => "journal_unavailable", "retryable" => true}}} =
             join(socket, @topic, resume(key, @topic, 0))
  end

  test "a cut between two pages is a gap for the next page", %{private: key, sequence: seq} do
    submit(key)
    for _ <- 1..70, do: assert({:ok, _} = Journal.append(%{kind: "unrelated"}))
    %{journal_sequence: through} = submit(key)
    submit(key)
    a = %{principal: "owner", gateway: "macus", target: host_id(), scopes: ["executions.read"]}
    a = Map.merge(a, %{api_version: "1", generation: nil})

    assert {:ok, %{events: [_, _, _], after: next, more: true}} = Events.page(a, @topic, seq)
    assert next < through
    cut(key, through)
    assert Events.page(a, @topic, next) == {:gap, through}
    assert Events.page(%{a | scopes: []}, @topic, next) == {:error, :execution_forbidden}
  end

  test "a renewal keeps the original cursor after a cut has passed it", %{
    socket: socket,
    private: key
  } do
    first = submit(key)
    assert {:ok, _, joined} = join(socket, @topic, resume(key, @topic, 0))
    assert_progress(first)
    monitor = Process.monitor(joined.channel_pid)
    # The page that carried these events also reached the join's own admission.
    :ok = :sys.suspend(joined.channel_pid)
    cut(key, first.journal_sequence)
    :ok = :sys.resume(joined.channel_pid)

    ref = push(joined, "renew", resume(key, @topic, 0))
    assert_reply ref, :ok, _, 1_000
    assert_progress(submit(key))
    refute_received {:DOWN, ^monitor, :process, _, _}
  end

  test "a gap tells nothing about other callers and needs read access", %{
    socket: socket,
    private: key
  } do
    allow("other")
    %{journal_sequence: start} = submit(key)
    submit(key, "other")
    own = submit(key)

    # Only the other caller's entries lie between, and none was removed.
    assert {:ok, _, joined} = join(socket, @topic, resume(key, @topic, start))
    assert_progress(own)
    refute_push "gap", _, 300
    Process.unlink(joined.channel_pid)
    ref = leave(joined)
    assert_reply ref, :ok, %{}, 1_000

    %{journal_sequence: through} = submit(key, "other")
    submit(key, "other")
    cut(key, through)

    # Whether the caller lost an event or never had one there, the answer is the same.
    for cursor <- [0, own.journal_sequence] do
      assert join(socket, @topic, resume(key, @topic, cursor)) == {:error, gap(through)}
    end

    Application.delete_env(:exos, Executions)

    assert {:error, %{"error" => %{"code" => "unknown_route"} = error}} =
             join(socket, @topic, resume(key, @topic, 0))

    refute Map.has_key?(error, "pruned_through")
  end

  test "recovery delivers a transition committed after the snapshot once and submits nothing", %{
    socket: socket,
    private: key
  } do
    %{journal_sequence: through} = submit(key)
    kept = submit(key)
    cut(key, through)
    assert join(socket, @topic, resume(key, @topic, 0)) == {:error, gap(through)}

    a = %{principal: "owner", gateway: "macus", target: host_id(), scopes: ["executions.read"]}
    a = Map.merge(a, %{api_version: "1", generation: nil})
    assert {:ok, %{after: snapshot, more: false} = page} = Reader.page(a, through)
    refute Map.has_key?(page, :pruned_through)
    assert snapshot == tip()

    seen = for %{"metadata" => %{"execution_id" => id}} <- page.entries, uniq: true, do: id
    assert seen == [kept.id]

    # Commits before the gateway can join after the snapshot.
    late = submit(key)
    intents = count("capability_intent")
    assert {:ok, _, joined} = join(socket, @topic, resume(key, @topic, snapshot))
    assert_progress(late)
    refute_push "execution", _, 300
    Process.unlink(joined.channel_pid)
    ref = leave(joined)
    assert_reply ref, :ok, %{}, 1_000

    # Replay after the cut gives the same state as well.
    assert {:ok, _, _} = join(socket, @topic, resume(key, @topic, through))
    assert_progress(kept)
    assert_progress(late)
    refute_push "execution", _, 300
    assert count("capability_intent") == intents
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

  # Intake accepts the other caller, and the dispatcher has no grant for them.
  defp assert_denied(%{id: id, journal_sequence: last}) do
    assert_push "execution", %{execution_id: ^id, stage: "recorded"}, 1_500
    assert_push "execution", %{execution_id: ^id, stage: "denied", sequence: ^last}, 1_500
  end

  # The socket of another principal, admitted like the first one.
  defp socket_for(key, principal) do
    headers = [{"upgrade", "websocket"}]
    named = %{"principal" => principal, "host" => @host, "path" => @uri}
    signed = claims(Map.put(named, "headers_sha256", Headers.sha256(headers)))
    {:ok, admitted} = Admission.admit(signed_request(signed, key, headers))
    socket(GatewaySocket, nil, %{upgrade: admitted.assertion})
  end

  defp put_env(module, value) do
    previous = Application.fetch_env(:exos, module)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:exos, module, old)
        :error -> Application.delete_env(:exos, module)
      end
    end)

    Application.put_env(:exos, module, value)
  end

  defp operator(name), do: put_env(Audit, %{{"macus", name, host_id()} => ["journal.read"]})
  defp as(name, scopes), do: %{"principal" => name, "scopes" => scopes}

  # A proposal for the approver `reviewer`.
  defp propose do
    :ok = Registry.register(Remove)
    on_exit(fn -> Registry.withdraw("fixture.remove") end)
    read = [%{permissions: ["fixture.read"], resources: GatewayReadFixture.input()}]
    decide = [%{permissions: ["approvals.decide"], resources: GatewayReadFixture.input()}]
    dispatch = Application.fetch_env!(:exos, Dispatcher)
    remove = &{"macus", &1, host_id(), "fixture.remove", "1"}
    Application.put_env(:exos, Dispatcher, Map.put(dispatch, remove.("owner"), read))
    put_env(Approvals, %{remove.("reviewer") => decide})
    request_removal()
  end

  defp request_removal do
    owner = %{gateway: "macus", principal: "owner", target: host_id(), scopes: ["fixture.read"]}
    input = GatewayReadFixture.input()
    {:ok, %{result: plan}} = Dispatcher.dry_run(owner, "fixture.remove", "1", input)
    plan
  end

  test "an operator follows every execution and approval on the target", %{private: key} do
    allow("other")
    operator("operator")
    first = submit(key)
    plan = propose()
    all = as("operator", ["journal.read"])
    socket = socket_for(key, "operator")
    assert {:ok, _, _} = join(socket, @topic, resume(key, @topic, 0, all))
    assert_progress(first)
    id = plan.approval_id

    assert_push "approval", %{approval_id: ^id, status: "pending", sequence: requested}, 1_000
    assert_denied(submit(key, "other"))
    reviewer = %{gateway: "macus", principal: "reviewer", target: host_id()}
    reviewer = Map.put(reviewer, :scopes, ["approvals.decide"])
    {:ok, :approve} = Approvals.decide(reviewer, plan, :approve)
    assert_push "approval", %{approval_id: ^id, status: "approved", sequence: decided}, 1_000
    assert decided > requested

    # A new join continues after the last event, here after the request.
    assert {:ok, _, _} = join(socket, @topic, resume(key, @topic, decided - 1, all))
    assert_push "approval", %{status: "approved", sequence: ^decided}, 1_000

    topic = "executions:" <> first.id
    assert {:ok, _, _} = join(socket, topic, resume(key, topic, 0, all))
    assert_progress(first)
    refute_push "execution", _, 300
  end

  test "an assigned approver receives only the request they can decide", %{private: key} do
    submit(key)
    %{approval_id: id, expires_at: expires} = propose()
    only = as("reviewer", ["approvals.decide"])
    socket = socket_for(key, "reviewer")
    assert {:ok, _, joined} = join(socket, @topic, resume(key, @topic, 0, only))
    monitor = Process.monitor(joined.channel_pid)
    assert_push "approval", request, 1_000
    assert %{approval_id: ^id, status: "pending", expires_at: ^expires} = request

    assert request |> Map.keys() |> Enum.sort() ==
             ~w(approval_id contract_version expires_at operation_id plan_sha256 sequence status)a

    receipt = submit(key)
    refute_push "execution", _, 600
    topic = "executions:" <> receipt.id

    assert {:error, %{"error" => %{"code" => "unknown_route"}}} =
             join(socket, topic, resume(key, topic, 0, only))

    Application.put_env(:exos, Approvals, %{})
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500
  end

  for change <- [:decided, :withdrawn] do
    test "a request #{change} between two pushes does not reach its approver", %{private: key} do
      only = as("reviewer", ["approvals.decide"])
      socket = socket_for(key, "reviewer")
      first = propose()
      assert {:ok, _, joined} = join(socket, @topic, resume(key, @topic, 0, only))
      first_id = first.approval_id
      assert_push "approval", %{approval_id: ^first_id}, 1_000
      :ok = :sys.suspend(joined.channel_pid)
      # Both are in the next page, and the second closes while the first is sent.
      %{approval_id: sent} = request_removal()
      closing = request_removal()

      close =
        case unquote(change) do
          :decided ->
            reviewer = %{gateway: "macus", principal: "reviewer", target: host_id()}
            reviewer = Map.put(reviewer, :scopes, ["approvals.decide"])
            fn -> {:ok, :deny} = Approvals.decide(reviewer, closing, :deny) end

          :withdrawn ->
            fn -> Registry.withdraw("fixture.remove") end
        end

      :sys.replace_state(joined.channel_pid, fn state ->
        Process.put(:close, close)
        %{state | serializer: Close}
      end)

      :ok = :sys.resume(joined.channel_pid)
      assert [{"approval", %{approval_id: ^sent}}] = pushed(1)

      # The grants are the same, so the stream goes on after the request it left out.
      if unquote(change) == :withdrawn, do: :ok = Registry.register(Remove)
      %{approval_id: later} = request_removal()
      assert [{"approval", %{approval_id: ^later}}] = pushed(1)
    end
  end

  test "an operator who loses the grant keeps only their own executions", %{
    socket: socket,
    private: key
  } do
    allow("other")
    operator("owner")
    both = as("owner", ["executions.read", "journal.read"])
    assert {:ok, _, joined} = join(socket, @topic, payload(key, both))
    assert_denied(submit(key, "other"))
    monitor = Process.monitor(joined.channel_pid)
    :ok = :sys.suspend(joined.channel_pid)
    own = submit(key)
    submit(key, "other")

    # Withdraw it after the page was read as an operator, before its first push.
    test = self()

    withdraw = fn _, _, %{query: query}, _ ->
      if self() == joined.channel_pid and query =~ "execution_id" do
        Application.put_env(:exos, Audit, %{})
        send(test, :withdrawn)
      end
    end

    :ok = :telemetry.attach("operator", [:ex_os, :repo, :query], withdraw, nil)
    on_exit(fn -> :telemetry.detach("operator") end)
    :ok = :sys.resume(joined.channel_pid)
    assert_receive :withdrawn, 1_500

    assert_progress(own)
    assert_progress(submit(key))
    refute_push "execution", _, 300
    refute_received {:DOWN, ^monitor, :process, _, _}
  end

  # The events pushed, in order of arrival. A busy machine may take long for each of the
  # `expected` ones. Only after them does a quiet stream show that nothing else comes.
  defp pushed(expected, quiet \\ 600) do
    receive do
      %Phoenix.Socket.Message{event: name, payload: payload}
      when name in ~w(execution approval) ->
        [{name, payload} | pushed(max(expected - 1, 0), quiet)]
    after
      if(expected > 0, do: 10_000, else: quiet) -> []
    end
  end

  defp progress(%{id: id, journal_sequence: last}) do
    for {stage, sequence} <- Enum.zip(~w(recorded running succeeded), (last - 2)..last),
        do: {"execution", %{execution_id: id, sequence: sequence, stage: stage}}
  end

  test "executions and approvals in one page never share a sequence", %{private: key} do
    allow("other")
    operator("operator")
    all = as("operator", ["journal.read"])
    socket = socket_for(key, "operator")
    assert {:ok, _, joined} = join(socket, @topic, payload(key, all))
    :ok = :sys.suspend(joined.channel_pid)
    from = tip()

    submit(key)
    plan = propose()
    submit(key, "other")
    reviewer = %{gateway: "macus", principal: "reviewer", target: host_id()}
    {:ok, :deny} = Approvals.decide(Map.put(reviewer, :scopes, ["approvals.decide"]), plan, :deny)
    submit(key)

    # All of it is one page, so nothing but the sequences separates the two kinds.
    a = Map.merge(reviewer, %{principal: "operator", scopes: ["journal.read"]})
    a = Map.merge(a, %{api_version: "1", generation: nil})
    assert {:ok, %{events: page, more: false}} = Events.page(a, @topic, from)
    kinds = page |> Enum.map(&elem(&1, 0)) |> Enum.dedup()
    assert kinds == ~w(execution approval execution approval execution)

    # A client drops a push whose sequence is not above its last one.
    sequences = for {_, event} <- page, do: event.sequence
    assert sequences == sequences |> Enum.sort() |> Enum.uniq()

    :ok = :sys.resume(joined.channel_pid)
    assert pushed(length(page)) == page
    Process.unlink(joined.channel_pid)
    :ok = close(joined)

    # A replay from any of these events gives exactly the ones after it.
    for {sequence, index} <- Enum.with_index(sequences, 1) do
      assert {:ok, _, joined} = join(socket, @topic, resume(key, @topic, sequence, all))
      later = Enum.drop(page, index)
      assert pushed(length(later), 300) == later
      Process.unlink(joined.channel_pid)
      :ok = close(joined)
    end
  end

  test "the operator view needs the scope and the grant together", %{
    socket: socket,
    private: key
  } do
    allow("other")
    submit(key, "other")
    propose()
    own = progress(submit(key))
    grant = %{{"macus", "owner", host_id()} => ["journal.read"]}

    for {grants, scopes} <- [
          {%{}, ["executions.read"]},
          {%{}, ["approvals.decide", "executions.read", "journal.read"]},
          {grant, ["executions.read"]}
        ] do
      put_env(Audit, grants)
      params = resume(key, @topic, 0, as("owner", scopes))
      assert {:ok, _, joined} = join(socket, @topic, params)
      assert pushed(length(own)) == own
      Process.unlink(joined.channel_pid)
      :ok = close(joined)
    end

    # The scope alone opens nothing.
    put_env(Audit, %{})
    params = resume(key, @topic, 0, as("owner", ["journal.read"]))
    assert {:error, %{"error" => %{"code" => "unknown_route"}}} = join(socket, @topic, params)
  end

  for {moment, serializer} <- [{"before the page is read", nil}, {"between two pushes", Withdraw}],
      {rest, scopes} <- [
        {"keeps its own executions", ["executions.read", "journal.read"]},
        {"closes without another grant", ["journal.read"]}
      ] do
    test "a grant withdrawn #{moment} stops events committed earlier: the stream #{rest}", %{
      socket: socket,
      private: key
    } do
      allow("other")
      operator("owner")
      scopes = unquote(scopes)
      assert {:ok, _, joined} = join(socket, @topic, payload(key, as("owner", scopes)))
      monitor = Process.monitor(joined.channel_pid)
      :ok = :sys.suspend(joined.channel_pid)

      # Committed while the caller is still an operator, and not delivered yet.
      %{id: foreign} = submit(key, "other")
      propose()
      own = progress(submit(key))

      sent =
        if serializer = unquote(serializer) do
          :sys.replace_state(joined.channel_pid, &%{&1 | serializer: serializer})
          1
        else
          Application.put_env(:exos, Audit, %{})
          0
        end

      :ok = :sys.resume(joined.channel_pid)
      continues = "executions.read" in scopes
      # Nothing can follow once the stream has closed.
      unless continues, do: assert_receive({:DOWN, ^monitor, :process, _, :normal}, 10_000)
      expected = if continues, do: own, else: []
      {before, later} = Enum.split(pushed(sent + length(expected)), sent)

      for {name, event} <- before,
          do: assert({name, event.execution_id} == {"execution", foreign})

      assert length(before) == sent

      assert later == expected
      refute_received {:DOWN, ^monitor, :process, _, _}
    end
  end

  test "a renewal without the operator scope narrows the stream from then on", %{
    socket: socket,
    private: key
  } do
    allow("other")
    operator("owner")
    both = as("owner", ["executions.read", "journal.read"])
    assert {:ok, _, joined} = join(socket, @topic, payload(key, both))
    assert_denied(submit(key, "other"))
    ref = push(joined, "renew", payload(key))
    assert_reply ref, :ok, %{}, 1_000
    submit(key, "other")
    own = progress(submit(key))
    assert pushed(length(own)) == own
  end

  test "a signing key replaced during the check before a push stops that push", %{
    socket: socket,
    private: key
  } do
    %{id: id, journal_sequence: last} = submit(key)
    topic = "executions:" <> id
    assert {:ok, _, joined} = join(socket, topic, resume(key, topic, last))
    monitor = Process.monitor(joined.channel_pid)
    test = self()
    {replacement, _} = keypair()

    # Reading the receipt again belongs to the check before a push. Act once one arrived.
    replace = fn _, _, %{source: source}, _ ->
      {:messages, sent} = Process.info(test, :messages)
      pushed? = Enum.any?(sent, &match?(%Phoenix.Socket.Message{event: "execution"}, &1))
      if source == "executions" and self() != test and pushed?, do: Keys.put(seed(replacement))
    end

    :ok = :telemetry.attach("replace", [:ex_os, :repo, :query], replace, nil)
    on_exit(fn -> :telemetry.detach("replace") end)
    # Let the joined stream deliver all three events from here.
    :sys.replace_state(joined.channel_pid, &Phoenix.Socket.assign(&1, :position, 0))
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500
    assert_push "execution", %{stage: "recorded"}
    refute_push "execution", _, 50
  end

  test "no reader crosses to an enrollment generation or another target", %{private: key} do
    put_env(Audit, %{
      {"macus", "operator", host_id()} => ["journal.read"],
      {"macus", "operator", "exos-vz-2"} => ["journal.read"]
    })

    %{id: id} = submit(key)
    a = %{principal: "operator", gateway: "macus", target: host_id(), scopes: ["journal.read"]}
    a = Map.merge(a, %{api_version: "1", generation: nil})

    for topic <- [@topic, "executions:" <> id] do
      assert {:ok, %{events: [_, _, _]}} = Events.page(a, topic, 0)
      assert Events.page(%{a | generation: 3}, topic, 0) == {:error, :unsupported_execution_api}
      assert {:error, _} = Events.allowed(%{a | generation: 3}, topic)
      assert {:error, _} = Events.allowed(%{a | target: "exos-vz-2"}, topic)
    end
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

  describe "a join with a namespace" do
    defp filtered(key, query, params, extra \\ %{}),
      do: key |> payload(Map.put(extra, "path", "/#{@topic}?#{query}")) |> Map.merge(params)

    # Two rounds of one execution in each namespace. Returns those of `web`.
    defp mixed do
      ids = for name <- ["web", "builds", "web", nil], do: {name, execution_in("owner", name)}
      {:ok, _} = Replay.rebuild()
      for {"web", id} <- ids, do: id
    end

    defp progressed(ids) do
      for id <- ids,
          stage <- ~w(recorded running succeeded),
          do: assert_push("execution", %{execution_id: ^id, stage: ^stage}, 1_500)

      refute_push "execution", _, 300
    end

    test "replays and follows only that one", %{socket: socket, private: key} do
      first = mixed()
      params = filtered(key, "after=0&namespace=web", %{"after" => 0, "namespace" => "web"})
      assert {:ok, _, joined} = join(socket, @topic, params)
      progressed(first)
      progressed(mixed())

      # A renewal keeps the filter, named or not, and cannot change it.
      for named <- [%{}, %{"namespace" => "web"}] do
        ref = push(joined, "renew", filtered(key, "after=0&namespace=web", named))
        assert_reply ref, :ok, %{}, 1_000
      end

      for {query, named} <- [
            {"after=0&namespace=builds", %{"namespace" => "builds"}},
            {"after=0&namespace=web", %{"namespace" => "builds"}},
            {"after=0&namespace=web", %{"namespace" => nil}},
            {"after=0", %{"namespace" => nil}},
            {"after=0", %{}}
          ] do
        ref = push(joined, "renew", filtered(key, query, named))
        assert_reply ref, :error, %{"error" => %{"code" => "request_mismatch"}}, 1_000
      end

      progressed(mixed())
    end

    test "can start now, and ask for what belongs to none", %{socket: socket, private: key} do
      mixed()
      params = filtered(key, "namespace=-", %{"namespace" => "-"})
      assert {:ok, _, _} = join(socket, @topic, params)
      submitted = submit(key)
      mixed()
      assert_progress(submitted)
      assert_push "execution", %{stage: "recorded", execution_id: id}, 1_500
      assert %{namespace: nil} = Repo.get!(Executions.Execution, id)
      for stage <- ~w(running succeeded), do: assert_push("execution", %{stage: ^stage}, 1_500)
      refute_push "execution", _, 300
    end

    test "is refused if the signature is about another path", %{socket: socket, private: key} do
      mismatch = {:error, %{"error" => %{"code" => "request_mismatch"}}}
      web = %{"namespace" => "web"}

      for {query, params} <- [
            {"namespace=builds", web},
            {"after=0", Map.put(web, "after", 0)},
            {"namespace=web", %{}},
            {"namespace=web&after=0", Map.put(web, "after", 0)},
            {"namespace=a/b", %{"namespace" => "a/b"}},
            {"namespace=", %{"namespace" => ""}},
            {"namespace=1", %{"namespace" => 1}}
          ] do
        assert {:error, %{"error" => error}} = join(socket, @topic, filtered(key, query, params))
        assert {:error, %{"error" => Map.take(error, ["code"])}} == mismatch
      end

      # One execution has one namespace, so its stream takes no filter.
      topic = "executions:" <> hd(mixed())
      params = payload(key, %{"path" => "/#{topic}?namespace=web"}) |> Map.merge(web)
      assert {:error, %{"error" => %{"code" => "request_mismatch"}}} = join(socket, topic, params)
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
    assert_reply ref, :error, %{"error" => %{"code" => "assertion_replayed"}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_500
  end

  test "renewal needs a fresh assertion and replaces the original timer", %{
    socket: socket,
    private: key
  } do
    assert {:ok, _, joined} = join(socket, @topic, payload(key, %{"deadline" => now() + 500}))
    monitor = Process.monitor(joined.channel_pid)
    ref = push(joined, "renew", payload(key, %{"deadline" => now() + 1_000}))
    assert_reply ref, :ok, %{}, 1_000
    send(joined.channel_pid, {:timeout, joined.assigns.timer, :expire})
    refute_receive {:DOWN, ^monitor, :process, _, _}, 600
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_200
  end
end
