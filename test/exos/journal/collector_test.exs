defmodule ExOS.Journal.CollectorTest do
  @moduledoc """
  Output that outlives an unwritable journal and a restart of the runtime. The producer
  forgets a chunk once ExOS releases it, so a chunk released too early is lost here too.
  """
  use ExOS.DataCase

  import ExOS.JournalFixtures
  import ExUnit.CaptureLog

  alias ExOS.Capability.Runtime
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal
  alias ExOS.Journal.{Collector, Entry, Replay, Retention, Spool, Storage}
  alias ExOS.SealReader

  defmodule Source do
    @moduledoc "A provider that holds the output of one operation until it is released."
    @behaviour ExOS.Journal.Producer
    use Agent

    def start_link(_) do
      state = %{chunks: %{}, end: nil, released: 0, asked: [], runs: 0}
      Agent.start_link(fn -> state end, name: __MODULE__)
    end

    def run, do: Agent.update(__MODULE__, &%{&1 | runs: &1.runs + 1})
    def state, do: Agent.get(__MODULE__, & &1)
    def finish(code), do: Agent.update(__MODULE__, &%{&1 | end: code})

    def emit(texts) do
      Agent.update(__MODULE__, fn state ->
        next = map_size(state.chunks) + 1

        %{
          state
          | chunks:
              Map.merge(
                state.chunks,
                Map.new(Enum.with_index(texts, next), fn {t, n} -> {n, t} end)
              )
        }
      end)
    end

    @impl true
    def read("operation-1", n) do
      Agent.get_and_update(__MODULE__, fn state ->
        reply =
          case state.chunks do
            _ when n <= state.released -> {:error, :unrecoverable}
            %{^n => bytes} -> {:chunk, bytes}
            _ when is_binary(state.end) -> {:end, state.end}
            _ -> {:error, :unavailable}
          end

        {reply, %{state | asked: [n | state.asked]}}
      end)
    end

    @impl true
    def release("operation-1", n),
      do: Agent.update(__MODULE__, &%{&1 | released: max(&1.released, n)})
  end

  @moduletag :tmp_dir
  @chunks ["private output one", "private output two", "private output three"]

  setup %{tmp_dir: dir} do
    provision_reader()
    start_supervised!(Source)
    spool = Path.join(dir, "spool")
    previous = Application.get_env(:exos, Collector)
    Application.put_env(:exos, Spool, directory: spool)
    configure(%{"fixture" => Source})
    :ok = Spool.prepare()

    # Leave no collector behind, and a runtime without this test's spool.
    on_exit(fn ->
      Supervisor.terminate_child(ExOS.Supervisor, Runtime)
      Application.delete_env(:exos, Spool)
      Application.delete_env(:exos, Storage)

      if previous,
        do: Application.put_env(:exos, Collector, previous),
        else: Application.delete_env(:exos, Collector)

      {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Runtime)
    end)

    {:ok, spool: spool}
  end

  defp configure(producers),
    do: Application.put_env(:exos, Collector, producers: producers, retry_ms: 5)

  # A running execution whose operation started once.
  defp started(bytes \\ 200_000, intent \\ :intent) do
    id = execution("job", System.os_time(:millisecond), [intent])
    {:ok, attempt} = Collector.reserve(Repo.get!(Execution, id), "fixture", "operation-1", bytes)
    Source.run()
    attempt
  end

  defp stop, do: :ok = Supervisor.terminate_child(ExOS.Supervisor, Runtime)
  defp restart, do: Supervisor.restart_child(ExOS.Supervisor, Runtime)

  defp until(fun, attempts \\ 400) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("the collector did not get there")
      true -> Process.sleep(5) && until(fun, attempts - 1)
    end
  end

  defp stage(attempt), do: Repo.get!(Execution, attempt.execution_id).current_state
  defp ended?(attempt), do: stage(attempt) != "running" and attempt.id not in File.ls!(root())
  defp root, do: Application.fetch_env!(:exos, Spool)[:directory]
  defp file(attempt, n), do: Path.join([root(), attempt.id, "00000#{n}.json"])

  # Puts output into the spool while the journal is away, then stops the runtime.
  defp outage(attempt, texts, code) do
    durable = length(texts) + if(code, do: 1, else: 0)
    collected = fn -> Source.state().released == durable end

    collect = fn ->
      :ok = Collector.start(attempt)
      Source.emit(texts)
      if code, do: Source.finish(code)
      until(collected)
      stop()
    end

    capture_log(fn -> unwritable(collect) end)
  end

  defp entries(kind), do: Repo.all(from e in Entry, where: e.kind == ^kind, order_by: e.sequence)

  defp output do
    for entry <- entries("execution_output") do
      {Journal.metadata(entry)["ordinal"], open_content(entry)}
    end
  end

  defp gaps do
    for entry <- entries("journal"),
        %{"event" => "output_gap"} = m <- [Journal.metadata(entry)] do
      {m["missing_ordinal"], m["reason"]}
    end
  end

  defp outcomes, do: Enum.map(entries("capability_outcome"), &Journal.metadata/1)

  defp complete!(attempt) do
    assert output() == Enum.with_index(@chunks, fn text, n -> {n + 1, text} end)
    assert gaps() == []
    assert [%{"code" => "ok", "ordinal" => 4, "intent_sequence" => _} = outcome] = outcomes()
    refute is_map_key(outcome, "policy")
    assert stage(attempt) == "succeeded"
    assert Source.state().runs == 1
    assert Replay.verify() == {:ok, tip()}
  end

  test "the outcome names the policy that its intent was admitted under" do
    policy = %{"issuer" => "operator", "revision" => 1, "digest" => "sha256:one"}
    attempt = started(200_000, {:intent, %{"policy" => policy}})
    :ok = Collector.start(attempt)
    Source.finish("ok")
    until(fn -> ended?(attempt) end)
    assert [%{"code" => "ok", "policy" => ^policy}] = outcomes()
  end

  test "the output and the outcome have the namespace of their execution" do
    id = admitted_create(%{})
    {:ok, attempt} = Collector.reserve(Repo.get!(Execution, id), "fixture", "operation-1", 9_999)
    Source.run()
    :ok = Collector.start(attempt)
    Source.emit(["private output"])
    Source.finish("ok")
    until(fn -> ended?(attempt) end)

    for kind <- ["execution_output", "capability_outcome"],
        do: assert([%{namespace: "agents"}] = entries(kind))
  end

  test "output is imported in order, once, and only then leaves the spool", %{spool: spool} do
    attempt = started()
    assert Bitwise.band(File.stat!(spool).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(Path.join(spool, attempt.id)).mode, 0o777) == 0o700
    :ok = Collector.start(attempt)
    for text <- @chunks, do: Source.emit([text])
    Source.finish("ok")
    until(fn -> ended?(attempt) end)
    complete!(attempt)
    assert Source.state().released == 4
    assert File.ls!(spool) == []

    # The entry carries its import key and the metadata of its record.
    [first | _] = entries("execution_output")

    assert %{
             "execution_id" => id,
             "step_id" => "step",
             "attempt_id" => attempt_id,
             "ordinal" => 1,
             "record_sha256" => <<_::512>>,
             "content" => %{"length" => 18, "key_id" => _}
           } = Journal.metadata(first)

    assert {id, attempt_id} == {attempt.execution_id, attempt.id}
    assert {first.principal, first.gateway, first.target} == {"agent", "macus", host_id()}
  end

  test "a restart during the outage loses, repeats and exposes nothing", %{spool: spool} do
    attempt = started()
    before = tip()
    outage(attempt, Enum.take(@chunks, 2), nil)
    assert tip() == before
    assert Source.state().released == 2

    # Neither the spool nor the database shows the output.
    files = Path.wildcard(Path.join(spool, "**/*")) |> Enum.reject(&File.dir?/1)
    assert length(files) == 1 + 4 + 1
    for path <- files, do: refute(File.read!(path) =~ "private output")

    # The runtime does not start without the journal, and keeps the records.
    capture_log(fn -> unwritable(fn -> assert {:error, _} = restart() end) end)
    assert File.exists?(file(attempt, 1)) and File.exists?(file(attempt, 2))

    # What the spool holds is in the journal before the runtime accepts work, and the
    # execution keeps running instead of ending as indeterminate.
    assert {:ok, _} = restart()
    assert [{1, _}, {2, _}] = output()
    assert stage(attempt) == "running"

    Source.emit(Enum.drop(@chunks, 2))
    Source.finish("ok")
    until(fn -> ended?(attempt) end)
    complete!(attempt)
    for entry <- Repo.all(Entry), do: refute(entry.metadata =~ "private output")
  end

  test "an operation that finished during the outage completes at the restart" do
    attempt = started()
    outage(attempt, @chunks, "ok")
    assert {:ok, _} = restart()
    complete!(attempt)
    until(fn -> ended?(attempt) end)
  end

  test "records that were imported before a crash are only cleaned up", %{tmp_dir: dir} do
    attempt = started()
    outage(attempt, @chunks, "ok")
    copy = Path.join(dir, "copy")
    File.cp_r!(Path.join(root(), attempt.id), copy)
    assert {:ok, [^attempt]} = Collector.recover()
    complete!(attempt)
    last = tip()

    # The crash came after the last commit and before any file was removed.
    File.rm_rf!(Path.join(root(), attempt.id))
    File.cp_r!(copy, Path.join(root(), attempt.id))
    assert {:ok, _} = restart()
    until(fn -> ended?(attempt) end)
    assert tip() == last
    complete!(attempt)
    refute File.exists?(Path.join(root(), "conflicts"))
  end

  test "records imported before a crash in the middle are cleaned up too", %{tmp_dir: dir} do
    attempt = started()
    outage(attempt, Enum.take(@chunks, 2), nil)
    copy = Path.join(dir, "copy")
    File.cp_r!(Path.join(root(), attempt.id), copy)
    {:ok, _} = Collector.recover()
    File.cp!(Path.join(copy, "000001.json"), file(attempt, 1))
    File.cp!(Path.join(copy, "000002.json"), file(attempt, 2))
    last = tip()
    assert {:ok, _} = restart()
    assert tip() == last
    refute File.exists?(file(attempt, 1))
    Source.emit(Enum.drop(@chunks, 2))
    Source.finish("ok")
    until(fn -> ended?(attempt) end)
    complete!(attempt)
  end

  test "a record stored before a crash is released without being read again" do
    attempt = started()
    {:ok, content} = Journal.Content.seal(hd(@chunks))
    reference = Journal.Content.reference(content)
    fields = %{"kind" => "output", "content" => reference, "sealed" => content.sealed}
    :ok = Spool.put(attempt, 1, fields)
    Source.emit(@chunks)
    Source.finish("ok")
    :ok = Collector.start(attempt)
    until(fn -> ended?(attempt) end)
    complete!(attempt)
    refute 1 in Source.state().asked
  end

  test "the producer waits while a record cannot be stored or sealed" do
    attempt = started()
    slot = Path.join([root(), attempt.id, "slot-000001.json"])
    File.rm!(slot)
    File.mkdir!(slot)
    Source.emit(@chunks)
    Source.finish("ok")
    :ok = Collector.start(attempt)
    until(fn -> length(Source.state().asked) > 3 end)
    assert %{released: 0, asked: asked} = Source.state()
    assert Enum.uniq(asked) == [1]

    {:ok, seed} = Keys.current()
    :ok = Keys.put(%{seed | reader: nil})
    # A chunk that was sealed just before still finds the slot blocked.
    count = length(Source.state().asked)
    until(fn -> length(Source.state().asked) > count + 2 end)
    File.rmdir!(slot)
    count = length(Source.state().asked)
    until(fn -> length(Source.state().asked) > count + 3 end)
    assert Source.state().released == 0
    assert output() == []

    :ok = Keys.put(seed)
    until(fn -> ended?(attempt) end)
    complete!(attempt)
  end

  test "a missing record leaves a gap, keeps the rest and prevents success" do
    attempt = started()
    outage(attempt, @chunks, "ok")
    File.rm!(file(attempt, 2))
    log = capture_log(fn -> assert {:ok, _} = restart() end)
    log = log <> capture_log(fn -> until(fn -> ended?(attempt) end) end)
    assert log =~ "gap"
    assert [{1, _}, {3, _}] = output()
    assert gaps() == [{2, "unrecoverable"}]
    assert [%{"code" => "indeterminate", "recovery" => "output_gap"}] = outcomes()
    assert stage(attempt) == "indeterminate"

    last = tip()
    stop()
    assert {:ok, _} = restart()
    assert tip() == last
    assert Source.state().runs == 1
  end

  test "a changed record leaves a gap and is set aside" do
    attempt = started()
    outage(attempt, @chunks, "ok")
    # One record names another ordinal, and the end reports another outcome.
    for {n, from, to} <- [{2, ~s("ordinal":2), ~s("ordinal":3)}, {4, ~s("ok"), ~s("no")}] do
      bytes = File.read!(file(attempt, n))
      assert bytes =~ from
      File.write!(file(attempt, n), String.replace(bytes, from, to))
    end

    capture_log(fn ->
      assert {:ok, _} = restart()
      until(fn -> ended?(attempt) end)
    end)

    assert [{1, _}, {3, _}] = output()
    assert [{2, "corrupt"}, {4, "corrupt"} | _] = gaps()
    assert [%{"code" => "indeterminate"}] = outcomes()
    kept = File.ls!(Path.join([root(), "conflicts", attempt.id]))
    assert "000002.json" in kept
    refute Enum.any?(kept, &String.starts_with?(&1, "slot-"))
  end

  test "a damaged end needs no more space than was reserved" do
    attempt = started(65_536 * 3)
    outage(attempt, @chunks, "ok")
    File.write!(file(attempt, 4), "damaged")
    # As on a full disk, no further file can be stored.
    File.mkdir!(Path.join([root(), attempt.id, "slot-000005.json"]))

    capture_log(fn ->
      assert {:ok, _} = restart()
      until(fn -> ended?(attempt) end)
    end)

    assert length(output()) == 3
    assert gaps() == [{4, "corrupt"}]
    assert [%{"code" => "indeterminate", "recovery" => "output_gap"}] = outcomes()
  end

  test "a record that conflicts with an imported one never replaces it" do
    attempt = started()
    outage(attempt, @chunks, nil)
    {:ok, _} = Collector.recover()
    {:ok, content} = Journal.Content.seal("something else")
    reference = Journal.Content.reference(content)
    fields = %{"kind" => "output", "content" => reference, "sealed" => content.sealed}
    :ok = Spool.put(attempt, 2, fields)
    Source.finish("ok")

    capture_log(fn ->
      assert {:ok, _} = restart()
      until(fn -> ended?(attempt) end)
    end)

    assert output() == Enum.with_index(@chunks, fn text, n -> {n + 1, text} end)
    assert gaps() == [{2, "conflict"}]
    assert [%{"code" => "indeterminate", "recovery" => "output_gap"}] = outcomes()
    assert "000002.json" in File.ls!(Path.join([root(), "conflicts", attempt.id]))
  end

  test "output beyond the reservation or without its producer ends in a gap" do
    attempt = started(1)
    Source.emit(@chunks)

    capture_log(fn ->
      :ok = Collector.start(attempt)
      until(fn -> ended?(attempt) end)
    end)

    assert [{1, _}] = output()
    assert gaps() == [{2, "limit_exceeded"}]
    assert stage(attempt) == "indeterminate"
  end

  test "a producer that is gone after the restart ends in a gap" do
    attempt = started()
    outage(attempt, Enum.take(@chunks, 1), nil)
    configure(%{})

    capture_log(fn ->
      assert {:ok, _} = restart()
      until(fn -> ended?(attempt) end)
    end)

    assert [{1, _}] = output()
    assert gaps() == [{2, "unrecoverable_producer"}]
    assert stage(attempt) == "indeterminate"
  end

  test "a producer that crashes while it is asked is asked again" do
    attempt = started()
    stop_supervised!(Source)
    :ok = Collector.start(attempt)
    Process.sleep(30)
    start_supervised!(Source)
    Source.run()
    Source.emit(@chunks)
    Source.finish("ok")
    until(fn -> ended?(attempt) end)
    complete!(attempt)
  end

  test "nothing starts without a resumable producer and reserved space", %{spool: spool} do
    job = %{id: Ecto.UUID.generate(), step_id: "step"}
    reserve = &Collector.reserve(job, &1, &2, &3)
    assert reserve.("other", "operation-1", 10) == {:error, :unrecoverable_producer}
    assert reserve.("fixture", "two words", 10) == {:error, :spool_unavailable}
    assert reserve.("fixture", "operation-1", 0) == {:error, :spool_unavailable}
    assert reserve.("fixture", "operation-1", 65_536 * 1_025) == {:error, :spool_unavailable}

    # The file that would take the last record cannot be created.
    File.rm_rf!(spool)
    assert reserve.("fixture", "operation-1", 10) == {:error, :spool_unavailable}
    refute File.exists?(spool)
    Application.put_env(:exos, Spool, [])
    assert reserve.("fixture", "operation-1", 10) == {:error, :spool_unavailable}
    Application.put_env(:exos, Spool, directory: spool)
    :ok = Spool.prepare()

    previous = Application.fetch_env!(:exos, Retention)

    on_exit(fn ->
      Application.put_env(:exos, Retention, previous)
      :sys.replace_state(Retention, &%{&1 | low: false})
    end)

    Application.put_env(:exos, Retention, free_bytes: 1_000_000_000)
    Application.put_env(:exos, Storage, fn -> {:ok, 0} end)
    capture_log(fn -> assert reserve.("fixture", "operation-1", 10) == {:error, :storage_low} end)
    assert File.ls!(spool) == []

    Application.put_env(:exos, Retention, previous)
    assert {:ok, attempt} = reserve.("fixture", "operation-1", 65_537)
    slots = Path.wildcard(Path.join([spool, attempt.id, "slot-*"]))
    assert Enum.map(slots, &File.stat!(&1).size) == [98_304, 98_304, 98_304]
    :ok = Collector.cancel(attempt)
    assert File.ls!(spool) == []
  end

  test "the largest chunk fits its reserved file" do
    attempt = started(65_536)
    bytes = :crypto.strong_rand_bytes(65_536)
    Source.emit([bytes])
    Source.finish("failed")
    :ok = Collector.start(attempt)
    until(fn -> ended?(attempt) end)
    assert output() == [{1, bytes}]
    assert stage(attempt) == "failed"
  end

  test "a restart returns unused reservations and sets unreadable ones aside", %{spool: spool} do
    id = execution("unused", System.os_time(:millisecond), [], 9_000_000_000_000)
    {:ok, unused} = Collector.reserve(Repo.get!(Execution, id), "fixture", "operation-1", 10)
    attempt = started()
    File.write!(Path.join([spool, attempt.id, "attempt.json"]), "{}")
    File.mkdir!(Path.join(spool, "new-interrupted"))
    stop()

    capture_log(fn ->
      assert {:ok, _} = restart()
      until(fn -> File.ls!(spool) == ["conflicts"] end)
    end)

    assert File.ls!(Path.join(spool, "conflicts")) == [attempt.id]
    assert gaps() == [{nil, "unreadable_attempt"}]
    assert stage(attempt) == "indeterminate"
    assert stage(unused) == "recorded"
    assert Source.state().asked == []
  end

  test "the spool must be private", %{spool: spool} do
    File.chmod!(spool, 0o750)
    assert Collector.recover() == {:error, :journal_unavailable}
  end

  test "output sealed to an earlier reader key is imported after that key's own entry" do
    {first, _} = reader()
    {second, private} = SealReader.keypair()
    {third, _} = SealReader.keypair()
    {:ok, seed} = Keys.current()
    attempt = started()

    rotate = fn public ->
      {gateway, _} = keypair()

      {:ok, parsed} =
        Seed.parse(
          seed_document([{"macus", [{"k1", gateway, %{}}]}], %{
            "reader" => SealReader.document(public)
          })
        )

      :ok = Keys.put(%{seed | reader: parsed.reader})
      parsed.reader.key_id
    end

    # The key changes twice while the journal is away, so the second is never journaled.
    middle = rotate.(second)
    outage(attempt, @chunks, "ok")
    current = rotate.(third)
    assert {:ok, _} = restart()

    keys =
      for entry <- entries("policy"),
          %{"event" => "reader_key", "key_id" => id} <- [Journal.metadata(entry)],
          do: id

    assert [_, ^middle, ^current] = keys
    assert first != second
    assert length(entries("execution_output")) == 3
    [entry | _] = entries("execution_output")
    content = Repo.get_by!(Journal.Content, journal_sequence: entry.sequence)
    context = Journal.Content.context(host_id(), content.id)
    assert SealReader.open(private, context, content.sealed) == hd(@chunks)
    assert Replay.verify() == {:ok, tip()}
    until(fn -> ended?(attempt) end)
  end
end
