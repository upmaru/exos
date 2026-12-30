defmodule ExOS.Web.FeedOutageTest do
  @moduledoc "What a joined stream does while the database cannot be read."
  use ExOS.DataCase

  import Ecto.Query, only: []
  import ExOS.JournalFixtures, only: [cut!: 4, drop_contents: 0, expire_claims: 0, tip: 0]
  import ExOS.PolicyFixtures, only: [fields: 2, target: 0]
  import ExUnit.CaptureLog
  import Phoenix.ChannelTest

  alias ExOS.{Admission, Assertion, Executions, GatewayReadFixture}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.Audit
  alias ExOS.Executions.Events
  alias ExOS.Gateway.Keys
  alias ExOS.Policy.{Store, UnavailableError}
  alias ExOS.Web.GatewaySocket

  defmodule Interrupt do
    @moduledoc "Encodes like the test socket and makes the policy unreadable after one event."
    alias Phoenix.ChannelTest.NoopSerializer
    alias Phoenix.Socket.Message

    def encode!(%Message{event: "execution"} = message) do
      if Process.put(:interrupted, true) == nil,
        do: ExOS.Repo.query!("ALTER TABLE policy_installations RENAME TO unreadable")

      NoopSerializer.encode!(message)
    end

    def encode!(message), do: NoopSerializer.encode!(message)
  end

  @endpoint ExOS.Web.Endpoint
  @topic "activity:exos-vz-1"
  @host "macus.internal"
  @uri "/socket/websocket?vsn=2.0.0"
  @both ["executions.read", "journal.read"]

  setup do
    GatewayReadFixture.install()
    {public, key} = keypair()
    :ok = Keys.put(seed(public))
    previous = for k <- [Audit, Executions], do: {k, Application.fetch_env(:exos, k)}

    on_exit(fn ->
      Keys.put({:error, :no_seed})

      Enum.each(previous, fn
        {k, {:ok, value}} -> Application.put_env(:exos, k, value)
        {k, :error} -> Application.delete_env(:exos, k)
      end)
    end)

    headers = [{"upgrade", "websocket"}]
    upgrade = %{"host" => @host, "path" => @uri, "headers_sha256" => Headers.sha256(headers)}
    {:ok, admitted} = Admission.admit(signed_request(claims(upgrade), key, headers))
    socket = socket(GatewaySocket, nil, %{upgrade: admitted.assertion})
    {:ok, key: key, socket: socket}
  end

  defp payload(key, cursor, overrides \\ %{}) do
    signed =
      claims(
        Map.merge(
          %{
            "method" => "JOIN",
            "host" => @host,
            "path" => "/#{@topic}?after=#{cursor}",
            "api_version" => "1",
            "scopes" => ["executions.read"]
          },
          overrides
        )
      )

    %{"assertion" => Assertion.sign(signed, key), "after" => cursor}
  end

  # Joins after everything that is committed.
  defp follow(socket, key, overrides \\ %{}) do
    cursor = tip()
    assert {:ok, _, joined} = join(socket, @topic, payload(key, cursor, overrides))
    {joined, Process.monitor(joined.channel_pid)}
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
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    signed =
      claims(%{
        "method" => "POST",
        "host" => @host,
        "path" => "/executions",
        "principal" => principal,
        "api_version" => "1",
        "scopes" => GatewayReadFixture.scopes(),
        "headers_sha256" => Headers.sha256(headers),
        "body" => %{"length" => byte_size(bytes), "sha256" => digest}
      })

    request = signed_request(signed, key, headers)
    {:ok, admission} = Admission.admit(request)
    {:ok, delivery} = Admission.deliver(request, admission.journal_sequence)
    {:ok, receipt} = Executions.submit(%{delivery | body: bytes}, body)
    receipt
  end

  # Lets another caller submit, too.
  defp allow(principal) do
    grants = Application.fetch_env!(:exos, Executions)
    owner = Map.fetch!(grants, {"macus", "owner", host_id()})

    Application.put_env(
      :exos,
      Executions,
      Map.put(grants, {"macus", principal, host_id()}, owner)
    )
  end

  # A deployment policy that names the owner as an operator. The host does not.
  defp operator_by_policy do
    start_supervised!({Store, target: target(), mode: :standalone, issuer: "operator"})
    {:ok, :activated} = Store.activate(Jason.encode!(fields("standalone", %{})))
    Application.put_env(:exos, Audit, %{})
  end

  # Every query of this table fails until `fun` returns.
  defp unreadable(table, fun) do
    Repo.query!("ALTER TABLE #{table} RENAME TO unreadable")
    result = fun.()
    readable(table)
    result
  end

  defp readable(table), do: Repo.query!("ALTER TABLE unreadable RENAME TO #{table}")

  # Commits what `fun` does before the stream can see any of it.
  defp while_suspended(joined, fun) do
    :ok = :sys.suspend(joined.channel_pid)
    result = fun.()
    {result, fn -> :ok = :sys.resume(joined.channel_pid) end}
  end

  # Holds the only connection of the test database, so that every read is refused one.
  defp hold_connection do
    test = self()
    refuse_after(100)

    holder =
      spawn_link(fn ->
        Repo.checkout(
          fn ->
            send(test, :held)
            receive do: (:release -> :ok)
          end,
          timeout: 60_000
        )

        send(test, :released)
      end)

    assert_receive :held, 5_000

    fn ->
      send(holder, :release)
      assert_receive :released, 5_000
    end
  end

  # Other tests wait for their turn, see `config/test.exs`. Here the pool gives up on a read
  # that has waited for so many milliseconds, as that of a host does if all its connections
  # stay busy.
  defp refuse_after(limit) do
    %{pid: pool} = Ecto.Adapter.lookup_meta(Repo)
    %{mode: {:shared, owner}, checkouts: checkouts} = :sys.get_state(pool)
    {:owner, _, connection} = Map.fetch!(checkouts, owner)
    :sys.replace_state(connection, &%{&1 | timeout: limit})
  end

  defp outages(log), do: Regex.scan(~r/An event stream cannot read the database: \S+/, log)

  defp retryable do
    %{
      "error" => %{
        "code" => "journal_unavailable",
        "message" => "the journal cannot be read or written at the moment",
        "retryable" => true
      }
    }
  end

  # The next events, waiting for as many as expected and then for any that should not come.
  defp pushed(expected) do
    receive do
      %Phoenix.Socket.Message{event: "execution", payload: payload} ->
        [payload | pushed(max(expected - 1, 0))]
    after
      if(expected > 0, do: 10_000, else: 600) -> []
    end
  end

  defp progress(receipt), do: progress(receipt, ~w(recorded running succeeded))

  # Intake accepts the other caller, and the dispatcher has no grant for them.
  defp denied(receipt), do: progress(receipt, ~w(recorded denied))

  defp progress(%{id: id, journal_sequence: last}, stages) do
    for {stage, sequence} <- Enum.zip(stages, (last - length(stages) + 1)..last),
        do: %{execution_id: id, sequence: sequence, stage: stage}
  end

  test "a short failure sends nothing, keeps the stream open and then delivers each event once",
       %{socket: socket, key: key} do
    {joined, monitor} = follow(socket, key)

    log =
      capture_log(fn ->
        for table <- ["journal_entries", "journal_cuts"] do
          {receipt, resume} = while_suspended(joined, fn -> submit(key) end)

          unreadable(table, fn ->
            resume.()
            refute_receive %Phoenix.Socket.Message{}, 900
          end)

          assert pushed(3) == progress(receipt)
        end
      end)

    refute_received {:DOWN, ^monitor, _, _, _}

    # One line for each of the two outages, however many reads failed, and only the type.
    assert outages(log) ==
             List.duplicate(["An event stream cannot read the database: Exqlite.Error"], 2)

    assert length(String.split(log, "[warning]")) == 3
    for private <- ["owner", host_id(), "SELECT", "journal_"], do: refute(log =~ private)
  end

  test "a long failure closes the stream with a retryable reason, and a new join misses nothing",
       %{socket: socket, key: key} do
    {joined, monitor} = follow(socket, key)
    seen = submit(key)
    assert pushed(3) == progress(seen)
    {missed, resume} = while_suspended(joined, fn -> submit(key) end)

    log =
      capture_log(fn ->
        release = hold_connection()
        started = System.monotonic_time(:millisecond)
        resume.()
        assert_receive %Phoenix.Socket.Message{event: event, payload: reason}, 15_000
        assert System.monotonic_time(:millisecond) - started >= 5_000
        assert {event, reason} == {"unavailable", retryable()}
        assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_000
        release.()
      end)

    assert outages(log) == [
             ["An event stream cannot read the database: DBConnection.ConnectionError"]
           ]

    refute_received %Phoenix.Socket.Message{}

    assert {:ok, _, _} = join(socket, @topic, payload(key, seen.journal_sequence))
    assert pushed(3) == progress(missed)
  end

  test "a deadline and a replaced signing key still close the stream during a failure", %{
    socket: socket,
    key: key
  } do
    {replacement, _} = keypair()

    for {deadline, change} <- [
          {now() + 1_200, fn -> :ok end},
          {now() + 60_000, fn -> Keys.put(seed(replacement)) end}
        ] do
      {joined, monitor} = follow(socket, key, %{"deadline" => deadline})
      {_, resume} = while_suspended(joined, fn -> submit(key) end)

      unreadable("journal_entries", fn ->
        resume.()
        Process.sleep(400)
        change.()
        assert_receive {:DOWN, ^monitor, :process, _, :normal}, 2_000
      end)

      refute_received %Phoenix.Socket.Message{}
    end
  end

  test "a grant withdrawn during a failure closes the stream afterwards and sends nothing", %{
    socket: socket,
    key: key
  } do
    {joined, monitor} = follow(socket, key)
    {_, resume} = while_suspended(joined, fn -> submit(key) end)
    release = hold_connection()
    resume.()
    Process.sleep(400)
    Application.delete_env(:exos, Executions)
    refute_receive {:DOWN, ^monitor, _, _, _}, 600
    release.()

    # It looks like any other lost grant, without the new reason.
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 3_000
    refute_received %Phoenix.Socket.Message{}
  end

  test "a failure between two events of a page repeats none and loses none", %{
    socket: socket,
    key: key
  } do
    operator_by_policy()
    socket = %{socket | serializer: Interrupt}
    {joined, _} = follow(socket, key, %{"scopes" => @both})
    {receipt, resume} = while_suspended(joined, fn -> submit(key) end)
    [first | rest] = progress(receipt)
    resume.()
    assert_receive %Phoenix.Socket.Message{event: "execution", payload: ^first}, 5_000
    refute_receive %Phoenix.Socket.Message{}, 700
    readable("policy_installations")
    assert pushed(2) == rest
  end

  test "a gap waits for the check of the grants", %{socket: socket, key: key} do
    operator_by_policy()
    {joined, monitor} = follow(socket, key, %{"scopes" => @both})
    channel = joined.channel_pid

    {through, resume} =
      while_suspended(joined, fn ->
        %{journal_sequence: through} = submit(key)
        drop_contents()
        expire_claims()
        cut!(host_id(), keypair(), key, through)
        through
      end)

    # Between the page that finds the gap and the check before its push.
    interrupt = fn _, _, %{source: source}, _ ->
      if source == "journal_cuts" and self() == channel and Process.put(:done, true) == nil,
        do: Repo.query!("ALTER TABLE policy_installations RENAME TO unreadable")
    end

    :ok = :telemetry.attach("interrupt", [:ex_os, :repo, :query], interrupt, nil)
    on_exit(fn -> :telemetry.detach("interrupt") end)
    resume.()
    refute_receive %Phoenix.Socket.Message{}, 700
    refute_received {:DOWN, ^monitor, _, _, _}
    readable("policy_installations")

    assert_receive %Phoenix.Socket.Message{event: "gap", payload: %{"error" => gap}}, 2_000
    assert %{"code" => "activity_gap", "pruned_through" => ^through} = gap
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 1_000
  end

  test "a failed read of the policy skips no event of another caller", %{
    socket: socket,
    key: key
  } do
    allow("other")
    operator_by_policy()
    {joined, _} = follow(socket, key, %{"scopes" => @both})
    assert denied(submit(key, "other")) == pushed(2)

    :ok = :sys.suspend(joined.channel_pid)
    missed = submit(key, "other")

    unreadable("policy_installations", fn ->
      :ok = :sys.resume(joined.channel_pid)
      Process.sleep(700)
    end)

    assert denied(missed) == pushed(2)
  end

  test "a renewal or a join during a failed read can be repeated", %{socket: socket, key: key} do
    operator_by_policy()
    both = %{"scopes" => @both}
    cursor = tip()
    {joined, monitor} = follow(socket, key, both)

    log =
      capture_log(fn ->
        unreadable("policy_installations", fn ->
          ref = push(joined, "renew", payload(key, cursor, both))
          assert_reply ref, :error, reason, 2_000
          assert reason == retryable()
          assert join(socket, @topic, payload(key, cursor, both)) == {:error, retryable()}
        end)
      end)

    assert outages(log) == [
             ["An event stream cannot read the database: ExOS.Policy.UnavailableError"]
           ]

    refute_received {:DOWN, ^monitor, _, _, _}
    ref = push(joined, "renew", payload(key, cursor, both))
    assert_reply ref, :ok, _, 2_000

    # A grant that is really gone still ends the stream.
    Application.delete_env(:exos, Executions)
    :ok = stop_supervised(Store)
    push(joined, "renew", payload(key, cursor, both))
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 2_000
    refute_received %Phoenix.Socket.Message{}
  end

  test "only a policy that cannot be read is a failed read", %{key: key} do
    before = tip()
    %{id: id} = submit(key)
    allow("other")
    submit(key, "other")
    a = %{principal: "owner", gateway: "macus", target: host_id(), scopes: @both}
    a = Map.merge(a, %{api_version: "1", generation: nil})

    count = fn ->
      with {:ok, %{events: events}} <- Events.page(a, @topic, before), do: length(events)
    end

    # No policy is configured, or it names nobody: the caller's own events.
    assert count.() == 3
    previous = Application.fetch_env(:exos, Store)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:exos, Store, value)
        :error -> Application.delete_env(:exos, Store)
      end
    end)

    Application.put_env(:exos, Store, mode: :standalone)
    failed = {:unavailable, UnavailableError}
    assert count.() == failed
    operator_by_policy()
    assert count.() == 5

    unreadable("policy_installations", fn ->
      assert count.() == failed
      assert Events.allowed(a, @topic) == failed
      assert Audit.lookup(a, id) == {:error, :journal_unavailable}
      # Without the scope the policy does not matter.
      assert {:ok, %{events: [_, _, _]}} =
               Events.page(%{a | scopes: ["executions.read"]}, @topic, before)
    end)

    # The configured process stops in the middle of the read, and is then restarting.
    stop = fn _, _, %{source: source}, test ->
      if self() == test and source == "policy_installations" do
        :telemetry.detach("stop")
        :ok = stop_supervised(Store)
      end
    end

    :ok = :telemetry.attach("stop", [:ex_os, :repo, :query], stop, self())
    on_exit(fn -> :telemetry.detach("stop") end)
    assert count.() == failed
    assert Process.whereis(Store) == nil
    assert count.() == failed
  end

  test "a policy whose host nobody knows is a failed read too", %{key: key} do
    before = tip()
    %{id: id} = submit(key)
    allow("other")
    submit(key, "other")
    a = %{principal: "owner", gateway: "macus", target: host_id(), scopes: @both}
    a = Map.merge(a, %{api_version: "1", generation: nil})

    count = fn ->
      with {:ok, %{events: events}} <- Events.page(a, @topic, before), do: length(events)
    end

    # The policy is for the host of the seed.
    {:ok, seed} = Keys.current()
    start_supervised!({Store, mode: :standalone, issuer: "operator"})
    {:ok, :activated} = Store.activate(Jason.encode!(fields("standalone", %{})))
    Application.put_env(:exos, Audit, %{})
    assert count.() == 5

    capture_log(fn ->
      Keys.put({:error, :invalid})
      :sys.get_state(Store)
    end)

    failed = {:unavailable, UnavailableError}
    assert count.() == failed
    assert Events.allowed(a, @topic) == failed
    assert Audit.lookup(a, id) == {:error, :journal_unavailable}

    Keys.put(seed)
    :sys.get_state(Store)
    assert count.() == 5
  end

  test "a connection pool that has just died is a failed read", %{key: key} do
    a = %{principal: "owner", gateway: "macus", target: host_id(), scopes: ["executions.read"]}
    a = Map.merge(a, %{api_version: "1", generation: nil})
    submit(key)
    path = Path.join(System.tmp_dir!(), "pool-#{System.unique_integer([:positive])}.db")
    on_exit(fn -> for suffix <- ["", "-shm", "-wal"], do: File.rm(path <> suffix) end)
    options = [name: nil, database: path, pool: DBConnection.ConnectionPool]
    repo = start_supervised!({Repo, options}, restart: :temporary)

    # The supervisor has not noticed yet, so the repository still names the dead pool.
    [{_, pool, _, _}] = Supervisor.which_children(repo)
    :ok = :sys.suspend(repo)
    monitor = Process.monitor(pool)
    Process.exit(pool, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}, 1_000

    previous = Repo.put_dynamic_repo(repo)
    result = Events.page(a, @topic, 0)
    Repo.put_dynamic_repo(previous)
    :ok = :sys.resume(repo)
    assert result == {:unavailable, :exit}
    assert {:ok, %{events: [_, _, _]}} = Events.page(a, @topic, 0)
  end
end
