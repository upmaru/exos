defmodule ExOS.ProviderKit.FollowerTest do
  @moduledoc "Accepted work is followed to its end without anybody who reads its receipt."
  use ExUnit.Case, async: true
  import ExOS.ProviderKit.Fixture
  alias ExOS.ProviderKit.Receipts

  @id Receipts.id("exec-1", "step-1")
  @done {:completed, %{"status" => "created"}}

  defp stage({200, _, %{"receipt" => %{"stage" => stage}}}), do: stage
  defp stage(%{"stage" => stage}), do: stage

  # The receipt on disk. A read over the socket would ask the backend itself.
  defp stored(provider, id \\ @id) do
    {:ok, receipt} = Receipts.fetch(Module.concat(provider.name, Receipts), id)
    receipt
  end

  # A provider whose work is always accepted. Each lookup waits for the test's answer.
  defp accepting(opts \\ []) do
    provider([submit: fn _, _ -> {:accepted, %{"operation_id" => "op-1"}} end] ++ held(), opts)
  end

  defp held do
    test = self()

    [
      lookup: fn _, context ->
        send(test, {:asked, self(), context})
        receive(do: ({:answer, answer} -> answer.()))
      end
    ]
  end

  defp asked do
    assert_receive {:asked, lookup, context}, 5_000
    {lookup, context}
  end

  defp answer(lookup, answer), do: send(lookup, {:answer, fn -> answer end})

  # Returns once the receipt has left `accepted`.
  defp ended(provider, tries \\ 500) do
    receipt = stored(provider)

    cond do
      receipt["stage"] != "accepted" -> receipt
      tries == 0 -> flunk("the receipt is still accepted")
      true -> Process.sleep(10) && ended(provider, tries - 1)
    end
  end

  test "the end is stored and reported" do
    provider = accepting()
    observer = observe(provider.socket)
    assert stage(submit(provider, admitted(provider))) == "accepted"
    {lookup, context} = asked()
    assert %{execution_id: "exec-1", step_id: "step-1", target: "host-1"} = context
    # With the pause, a silent lookup has to end before Incus forgets the work.
    assert (context.deadline - System.system_time(:millisecond)) in 1..3_000
    assert stage(stored(provider)) == "accepted"
    answer(lookup, @done)
    assert %{"stage" => "completed", "result" => %{"status" => "created"}} = ended(provider)

    assert reported(observer, 3) == ["claimed", "accepted", "completed"]
  end

  # The stages that the observer is told. Other records may come in between.
  defp reported(_, 0), do: []

  defp reported(observer, count) do
    case read_frame(observer) do
      {%{"type" => "receipt", "receipt" => receipt}, observer} ->
        [receipt["stage"] | reported(observer, count - 1)]

      {_, observer} ->
        reported(observer, count)
    end
  end

  @tag capture_log: true
  test "work that still runs, or cannot be asked about, is asked about again" do
    provider = accepting()
    submit(provider, admitted(provider))

    for answer <- [
          fn -> :running end,
          fn -> :unavailable end,
          fn -> :nonsense end,
          fn -> raise "lost" end,
          fn -> exit(:lost) end
        ] do
      {lookup, _} = asked()
      send(lookup, {:answer, answer})
    end

    {lookup, _} = asked()
    assert stage(stored(provider)) == "accepted"
    answer(lookup, @done)
    assert stage(ended(provider)) == "completed"
    # Once for the submission, whatever the lookups came to.
    assert_received {:submit, _}
    refute_received {:submit, _}
  end

  test "work that the backend cannot attribute is indeterminate, and is left at that" do
    provider = accepting()
    submit(provider, admitted(provider))
    {lookup, _} = asked()
    monitor = Process.monitor(follower(lookup))
    answer(lookup, :unknown)
    receipt = ended(provider)
    assert %{"stage" => "indeterminate", "error" => %{"kind" => "unknown_outcome"}} = receipt
    assert_receive {:DOWN, ^monitor, _, _, :normal}, 5_000
    refute_received {:asked, _, _}
  end

  # The process behind a lookup, which asks again.
  defp follower(lookup) do
    {:links, [follower]} = Process.info(lookup, :links)
    follower
  end

  test "an end that a reader found first stays, and ends the following" do
    provider = accepting()
    submit(provider, admitted(provider))
    {follows, _} = asked()
    monitor = Process.monitor(follower(follows))
    reader = Task.async(fn -> receipt(provider, @id) end)
    {reads, _} = asked()
    answer(reads, @done)
    assert stage(Task.await(reader)) == "completed"
    # Too late, and the backend has forgotten the work.
    answer(follows, :unknown)
    assert_receive {:DOWN, ^monitor, _, _, :normal}, 5_000
    assert stage(stored(provider)) == "completed"
  end

  test "an end resolves what a reader could not attribute" do
    provider = accepting()
    submit(provider, admitted(provider))
    {follows, _} = asked()
    reader = Task.async(fn -> receipt(provider, @id) end)
    {reads, _} = asked()
    answer(reads, :unknown)
    assert stage(Task.await(reader)) == "indeterminate"
    monitor = Process.monitor(follower(follows))
    answer(follows, @done)
    assert_receive {:DOWN, ^monitor, _, _, :normal}, 5_000
    assert %{"stage" => "completed", "error" => nil} = stored(provider)
  end

  test "followed work leaves room for submissions, however much there is" do
    provider = accepting(concurrency: 1)

    for n <- 1..3 do
      admitted = admitted(provider, %{"execution_id" => "exec-#{n}"})
      assert stage(submit(provider, admitted)) == "accepted"
    end

    lookups = for _ <- 1..3, do: asked()

    assert Enum.sort(for {_, c} <- lookups, do: c.execution_id) == ["exec-1", "exec-2", "exec-3"]

    # Each is followed once.
    refute_received {:asked, _, _}
  end

  @tag capture_log: true
  test "finished work is not looked at any more" do
    provider = accepting()
    submit(provider, admitted(provider))
    {lookup, _} = asked()
    monitor = Process.monitor(follower(lookup))
    answer(lookup, @done)
    assert_receive {:DOWN, ^monitor, _, _, :normal}, 5_000
    :erlang.trace(Process.whereis(Module.concat(provider.name, Receipts)), true, [:receive])
    # Longer than the pause between two lookups.
    refute_receive {:trace, _, :receive, _}, 1_500
  end

  test "work that a reader finds running after all is followed again" do
    provider = accepting()
    submit(provider, admitted(provider))
    {lookup, _} = asked()
    answer(lookup, :unknown)
    assert %{"stage" => "indeterminate"} = ended(provider)
    reader = Task.async(fn -> receipt(provider, @id) end)
    {reads, _} = asked()
    answer(reads, :running)
    assert stage(Task.await(reader)) == "accepted"
    {lookup, _} = asked()
    answer(lookup, @done)
    assert stage(ended(provider)) == "completed"
  end

  test "an acceptance reported while the earlier following ends is not missed" do
    provider = accepting()
    submit(provider, admitted(provider))
    {lookup, _} = asked()
    monitor = Process.monitor(follower(lookup))
    # The process sees a receipt that is not accepted, and the news comes before its end.
    change_state(provider, "UPDATE receipts SET stage = 'indeterminate'")
    send(follower_of(provider), {:receipt, %{"id" => @id, "stage" => "accepted"}})
    answer(lookup, :unavailable)
    assert_receive {:DOWN, ^monitor, _, _, :normal}, 5_000
    change_state(provider, "UPDATE receipts SET stage = 'accepted'")
    {lookup, _} = asked()
    answer(lookup, @done)
    assert stage(ended(provider)) == "completed"
  end

  test "a receipt that is reported twice has one process" do
    provider = accepting()
    submit(provider, admitted(provider))
    asked()
    follower = follower_of(provider)
    send(follower, {:receipt, %{"id" => @id, "stage" => "accepted"}})
    assert map_size(:sys.get_state(follower).followed) == 1
  end

  test "following goes on after the follower or its process is lost" do
    provider = accepting()
    submit(provider, admitted(provider))
    {lookup, _} = asked()
    Process.exit(follower(lookup), :kill)
    {lookup, _} = asked()

    {:links, links} = Process.info(follower(lookup), :links)
    [follower] = links -- [lookup]
    guard = Receipts.guard(Module.concat(provider.name, Receipts))
    Process.exit(follower, :kill)
    {lookup, _} = asked()
    assert Receipts.guard(Module.concat(provider.name, Receipts)) == guard
    answer(lookup, @done)
    assert stage(ended(provider)) == "completed"
  end

  @tag capture_log: true
  test "an end that cannot be stored yet is kept until it can" do
    provider = accepting()
    submit(provider, admitted(provider))
    {lookup, _} = asked()
    change_state(provider, "ALTER TABLE receipts RENAME TO away")
    receipts = Module.concat(provider.name, Receipts)
    :erlang.trace(Process.whereis(receipts), true, [:receive])
    answer(lookup, @done)
    assert_receive {:trace, _, :receive, {_, _, {:record, @id, %{stage: "completed"}}}}, 5_000
    assert Receipts.fetch(receipts, @id) == {:error, :guard_unavailable}
    change_state(provider, "ALTER TABLE away RENAME TO receipts")
    # The backend said it once, and is not asked again.
    assert stage(ended(provider)) == "completed"
    refute_received {:asked, _, _}
  end

  defp change_state(provider, sql) do
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(provider.directory, "receipts.sqlite3"))
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
  end

  test "after a restart only accepted work of the same binding is followed" do
    provider = accepting()
    submit(provider, admitted(provider))
    asked()

    for opts <- [[generation: "8"], [target: "host-2"], [contract_version: "3"]] do
      :ok = stop_supervised(name(provider))
      other = provider(held(), [state_directory: provider.directory] ++ opts)
      # The follower has looked at every stored receipt when it answers this.
      follower = follower_of(other)
      eventually_idle(follower)
      assert stage(stored(other)) == "accepted"
      Process.put(:provider, other.name)
    end

    refute_received {:asked, _, _}
    :ok = stop_supervised(name(provider))
    provider = provider(held(), state_directory: provider.directory)
    {lookup, %{execution_id: "exec-1"}} = asked()
    answer(lookup, @done)
    assert stage(ended(provider)) == "completed"
  end

  defp name(provider), do: Process.get(:provider, provider.name)

  defp follower_of(provider) do
    children = Supervisor.which_children(provider.name)
    {_, pid, _, _} = List.keyfind(children, ExOS.ProviderKit.Follower, 0)
    pid
  end

  # Until it has resumed, and the processes that it started for that have ended.
  defp eventually_idle(follower) do
    if :sys.get_state(follower).followed != %{} do
      Process.sleep(10)
      eventually_idle(follower)
    end
  end
end
