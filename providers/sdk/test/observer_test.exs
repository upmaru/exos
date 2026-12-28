defmodule ExOS.Provider.ObserverTest do
  use ExUnit.Case, async: true
  import ExOS.Provider.Fixture
  import ExUnit.CaptureLog
  alias ExOS.Provider.{Bundle, Observer, Outcomes, Server}
  alias Exqlite.Sqlite3

  test "a receipt is sent at each change" do
    provider = provider()
    {%{"type" => "start"}, observer} = read_frame(observe(provider.socket))
    submit(provider, admitted(provider))

    assert {%{"type" => "receipt", "receipt" => %{"stage" => "claimed"}}, observer} =
             read_frame(observer)

    assert {%{"type" => "receipt", "receipt" => %{"stage" => "completed"}}, _} =
             read_frame(observer)
  end

  test "of a receipt that ExOS would not take, only the ID and the stage are sent" do
    provider = provider()
    {_, observer} = read_frame(observe(provider.socket))
    receipt = %{"id" => "receipt-1", "stage" => "completed", "result" => ""}
    empty = byte_size(Jason.encode!(%{"type" => "receipt", "receipt" => receipt}))
    # The message has exactly 256 KiB, and then one byte more.
    largest = %{receipt | "result" => String.duplicate("x", 262_144 - empty)}
    larger = %{receipt | "result" => largest["result"] <> "x"}

    Observer.publish(Module.concat(provider.name, Observers), {:receipt, largest})
    assert {%{"type" => "receipt", "receipt" => ^largest}, observer} = read_frame(observer)

    Observer.publish(Module.concat(provider.name, Observers), {:receipt, larger})
    assert {%{"type" => "receipt", "receipt" => hint}, _} = read_frame(observer)
    assert hint == %{"id" => "receipt-1", "stage" => "completed"}
  end

  test "a step whose receipt is too large for a message is answered and looked up as any other" do
    native_ref = %{"operation_id" => String.duplicate("x", 262_144)}
    submit = fn _, _ -> {:completed, native_ref, %{"status" => "created"}} end
    provider = provider(submit: submit)
    {%{"type" => "start"}, observer} = acknowledge_frame(observe(provider.socket))
    assert {200, _, %{"receipt" => receipt}} = submit(provider, admitted(provider))
    assert %{"id" => id, "native_ref" => ^native_ref} = receipt

    {%{"receipt" => %{"stage" => "claimed"}}, observer} = read_frame(observer)
    {%{"receipt" => hint}, observer} = read_frame(observer)
    assert hint == %{"id" => id, "stage" => "completed"}
    assert {200, _, %{"receipt" => ^receipt}} = receipt(provider, id)

    # The connection goes on.
    :ok = Outcomes.report(Server.outcomes(provider.name), 1, 200)
    assert {%{"sequence" => 1}, _} = read_frame(observer)
  end

  test "an outcome is kept across restarts until ExOS acknowledges it" do
    provider = provider()
    :ok = Outcomes.report(Server.outcomes(provider.name), 4211, 201, "container-1")
    provider = restart(provider)
    outcomes = Server.outcomes(provider.name)

    {frame, observer} = read_frame(observe(provider.socket))

    assert %{
             "type" => "outcome",
             "sequence" => 4211,
             "status" => 201,
             "resource" => "container-1"
           } = frame

    # Sent, but not acknowledged: the next connection gets it again.
    :gen_tcp.close(elem(observer, 0))
    {^frame, observer} = read_frame(observe(provider.socket))
    {%{"type" => "start"} = start, observer} = read_frame(observer)

    # One that ended meanwhile follows the acknowledgement of everything that was sent.
    :ok = Outcomes.report(outcomes, 4212, nil)
    send_frame(observer, %{"type" => "acknowledge", "id" => frame["id"]})
    assert silent?(observer)
    send_frame(observer, %{"type" => "acknowledge", "id" => start["id"]})
    {next, observer} = acknowledge_frame(observer)
    assert %{"sequence" => 4212, "status" => nil, "resource" => nil} = next
    assert silent?(observer)
    assert Outcomes.pending(outcomes) == []

    :ok = Outcomes.report(outcomes, 4213, 200)
    assert {%{"sequence" => 4213}, _} = read_frame(observer)
  end

  test "each start is reported once, after everything from before it" do
    provider = provider()
    # A start is sent again until it is acknowledged, always with the same ID.
    {first, _} = read_frame(observe(provider.socket))
    assert {^first, _} = read_frame(observe(provider.socket))
    assert Map.keys(first) == ~w(id start started_at type)
    assert %{"type" => "start", "start" => start, "started_at" => at} = first
    assert start =~ ~r/\A[A-Za-z0-9_-]{16,64}\z/
    assert_in_delta at, System.system_time(:millisecond), 60_000

    :ok = Outcomes.report(Server.outcomes(provider.name), 7, 200)
    provider = provider |> restart() |> restart()

    # The newest start says all that the others would have said.
    assert [%{"type" => "outcome", "sequence" => 7}, second] =
             Outcomes.pending(Server.outcomes(provider.name))

    assert second["type"] == "start" and second["start"] != start
    {_, observer} = acknowledge_frame(observe(provider.socket))
    {^second, observer} = acknowledge_frame(observer)
    :ok = Outcomes.report(Server.outcomes(provider.name), 8, 200)
    assert {%{"sequence" => 8}, _} = read_frame(observer)
  end

  test "a store that was killed reports a start behind what it had kept" do
    provider = provider()
    outcomes = Server.outcomes(provider.name)
    :ok = Outcomes.report(outcomes, 7, 200)
    [%{"type" => "start", "start" => first}, _] = Outcomes.pending(outcomes)
    pid = Process.whereis(outcomes)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, _, _, :killed}, 5_000

    # The connection is there again only after the store.
    eventually(fn -> outcomes |> Process.whereis() |> is_pid() end)

    assert [%{"sequence" => 7}, %{"type" => "start", "start" => second}] =
             Outcomes.pending(outcomes)

    assert second != first
  end

  test "a provider without operations reports too" do
    bundle = Bundle.routed(provider: "test-provider", version: "1.2.3")
    provider = provider([], bundle: bundle, handler: nil)
    {%{"type" => "start"}, observer} = acknowledge_frame(observe(provider.socket))
    :ok = Outcomes.report(Server.outcomes(provider.name), 7, 200)
    assert {%{"type" => "outcome", "sequence" => 7}, _} = read_frame(observer)
  end

  test "outcomes beyond the limit become one gap with its range and count" do
    provider = provider([], outcome_limit: 2)
    outcomes = Server.outcomes(provider.name)
    for sequence <- [10, 11, 14, 12, 13], do: :ok = Outcomes.report(outcomes, sequence, 200)

    assert [_, %{"sequence" => 10}, %{"sequence" => 11}, gap] = Outcomes.pending(outcomes)
    assert %{"type" => "gap", "first_sequence" => 12, "last_sequence" => 14, "count" => 3} = gap

    # That gap was handed out, so a later one is separate and nothing counts twice.
    :ok = Outcomes.report(outcomes, 15, 200)

    assert [_, _, _, ^gap, %{"type" => "gap", "first_sequence" => 15, "count" => 1}] =
             Outcomes.pending(outcomes)
  end

  test "outcomes that cannot be written become a gap before the next one" do
    provider = provider()
    outcomes = Server.outcomes(provider.name)
    pid = Process.whereis(outcomes)
    break(provider, "INSERT")

    log =
      capture_log(fn ->
        for sequence <- [12, 10, 11],
            do: assert({:error, :not_stored} = Outcomes.report(outcomes, sequence, 503))

        assert [%{"type" => "start"}] = Outcomes.pending(outcomes)
        # The rest of the provider goes on.
        assert {200, _, _} = submit(provider, admitted(provider))
      end)

    assert log =~ "Outcomes cannot be stored: disk full"
    mend(provider)
    :ok = Outcomes.report(outcomes, 13, 200)

    assert [_, gap, %{"type" => "outcome", "sequence" => 13}] = Outcomes.pending(outcomes)
    assert %{"type" => "gap", "first_sequence" => 10, "last_sequence" => 12, "count" => 3} = gap
    # It is written once.
    :ok = Outcomes.report(outcomes, 14, 200)
    assert [_, ^gap, _, %{"sequence" => 14}] = Outcomes.pending(outcomes)
    assert Process.whereis(outcomes) == pid
  end

  @tag :capture_log
  test "a provider starts without room for its outcomes, and reports the start later" do
    provider = provider()
    break(provider, "INSERT")
    provider = restart(provider)
    outcomes = Server.outcomes(provider.name)
    assert {200, _, _} = submit(provider, admitted(provider))
    assert {:error, :not_stored} = Outcomes.report(outcomes, 10, 503)

    # What is left from before is not lost with the write that failed.
    assert [%{"type" => "start", "start" => old}] = Outcomes.pending(outcomes)
    mend(provider)
    :ok = Outcomes.report(outcomes, 11, 200)

    assert [%{"type" => "start", "start" => new}, %{"type" => "gap", "count" => 1}, _] =
             Outcomes.pending(outcomes)

    assert new != old
  end

  @tag :capture_log
  test "what could not be written is written later, although nothing else happens" do
    # The test is the connection that waits.
    start_supervised!({Registry, keys: :duplicate, name: __MODULE__.Observers})
    {:ok, _} = Registry.register(__MODULE__.Observers, :observers, nil)
    store = %{directory: directory()}
    name = __MODULE__.Store
    opts = [name: name, directory: store.directory, observers: __MODULE__.Observers, retry_ms: 10]
    start_supervised!({Outcomes, opts})
    :ok = stop_supervised(Outcomes)
    break(store, "INSERT")
    start_supervised!({Outcomes, opts})
    assert {:error, :not_stored} = Outcomes.report(name, 10, 503)
    # It has tried again in vain, and will once more.
    retry = :sys.get_state(name).retry
    eventually(fn -> :sys.get_state(name).retry != retry end)
    refute_received :outcomes
    mend(store)

    assert_receive :outcomes, 5_000
    assert [%{"type" => "start"}, %{"type" => "gap", "count" => 1}] = Outcomes.pending(name)
  end

  test "a store of another version is refused" do
    directory = directory()
    {:ok, db} = Sqlite3.open(Path.join(directory, "outcomes.sqlite3"))
    :ok = Sqlite3.execute(db, "CREATE TABLE outcomes (id INTEGER); PRAGMA user_version = 1")
    :ok = Sqlite3.close(db)
    opts = [name: __MODULE__.Old, directory: directory, observers: __MODULE__.None]
    assert {:error, {{error, _}, _}} = start_supervised({Outcomes, opts})
    assert Exception.message(error) == "unknown state version 1"
  end

  @tag :capture_log
  test "a record that cannot be removed is not sent again, and takes no place" do
    provider = provider([], outcome_limit: 1)
    outcomes = Server.outcomes(provider.name)
    :ok = Outcomes.report(outcomes, 10, 200)
    break(provider, "DELETE")
    {_, observer} = read_frame(observe(provider.socket))
    {%{"sequence" => 10}, observer} = acknowledge_frame(observer)
    eventually(fn -> Outcomes.pending(outcomes) == [] end)
    :ok = Outcomes.report(outcomes, 11, 200)
    assert {%{"sequence" => 11}, _} = read_frame(observer)
    mend(provider)
    # The next acknowledgement removes both.
    [%{"id" => id}] = Outcomes.pending(outcomes)
    :ok = Outcomes.acknowledge(outcomes, id)
    assert [%{"type" => "start"}] = Outcomes.pending(Server.outcomes(restart(provider).name))
  end

  test "an acknowledgement removes nothing that was not sent" do
    provider = provider()
    outcomes = Server.outcomes(provider.name)
    [%{"id" => id}] = Outcomes.pending(outcomes)
    :ok = Outcomes.report(outcomes, 10, 200)
    :ok = Outcomes.acknowledge(outcomes, id + 100)
    assert [%{"sequence" => 10}] = Outcomes.pending(outcomes)
  end

  test "a resource that ExOS would refuse is not kept" do
    provider = provider()
    outcomes = Server.outcomes(provider.name)

    for resource <- ["", "a b", "a\n", <<255>>, String.duplicate("x", 257)],
        do: assert_raise(ArgumentError, fn -> Outcomes.report(outcomes, 10, 201, resource) end)

    :ok = Outcomes.report(outcomes, 10, 201, String.duplicate("x", 256))
  end

  test "an unknown frame closes the connection" do
    provider = provider()
    {_, {socket, ""} = observer} = read_frame(observe(provider.socket))
    send_frame(observer, %{"type" => "other"})
    assert <<0x88, _, 1008::16, _::binary>> = read_to_end(socket)
  end

  defp restart(provider) do
    :ok = stop_supervised(provider.name)
    provider([], state_directory: provider.directory)
  end

  # Every such statement on the outcomes fails from now on, as on a full disk.
  defp break(provider, statement) do
    sql(provider, """
    CREATE TRIGGER broken BEFORE #{statement} ON outcomes
    BEGIN SELECT RAISE(ABORT, 'disk full'); END
    """)
  end

  defp mend(provider), do: sql(provider, "DROP TRIGGER broken")

  defp sql(provider, sql) do
    {:ok, db} = Sqlite3.open(Path.join(provider.directory, "outcomes.sqlite3"))
    :ok = Sqlite3.execute(db, sql)
    :ok = Sqlite3.close(db)
  end
end
