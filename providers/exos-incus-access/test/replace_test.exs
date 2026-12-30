defmodule ExOS.IncusAccess.ReplaceTest do
  # It captures the log, which all tests share.
  use ExUnit.Case, async: false

  import ExOS.IncusAccess.Machine
  import ExUnit.CaptureLog

  alias ExOS.IncusAccess.{Disk, Handover, Keeper, Lists, Pair, Removal}
  alias ExOS.IncusAccess.ScriptedIncus, as: Incus

  @next %{"revision" => 13, "generation" => 2}

  setup do
    {:ok, m: new()}
  end

  defp ready(m, changes \\ %{}) do
    m = start(m)
    assert {:ok, %{state: "ready"}} = put(m, changes)
    m = similar(m)
    Incus.requests(m.incus)
    m
  end

  # One entry and one complete pair, which the provider has, and nothing of any other.
  defp whole!(m, generation) do
    assert %{state: "ready", projects: ["agents"], certificate: certificate} = status(m)
    assert certificate.generation == generation
    assert %{"projects" => ["agents"], "restricted" => true, "type" => "client"} = own = own(m)
    assert own["fingerprint"] == certificate.fingerprint
    assert handover(m)["client"] == certificate.fingerprint
    assert [{pair, "accepted"}] = record(m).pairs
    assert own["name"] == Pair.name(pair)
    assert Enum.sort(File.ls!(m.options.directory)) == [Pair.directory(pair), "record.json"]
    certificate.fingerprint
  end

  describe "a list with a higher generation" do
    test "replaces the certificate, and the old entry goes first", %{m: m} do
      m = ready(m)
      old = whole!(m, 1)
      assert {:ok, _} = put(m, @next)
      new = whole!(m, 2)
      assert new != old

      assert [{"POST", _, %{"projects" => []}}, {"DELETE", path, _}, {"PUT", _, changes}] =
               Incus.writes(m.incus)

      assert path =~ old
      assert changes["projects"] == ["agents"]
    end

    test "changes nothing if it arrives again", %{m: m} do
      m = ready(m)
      put(m, @next)
      before = {whole!(m, 2), Incus.get(m.incus).certificates}
      Incus.requests(m.incus)
      assert {:ok, %{state: "ready"}} = put(m, @next)
      m = restart(m)
      assert {:ok, %{state: "ready"}} = put(m, @next)
      assert {whole!(m, 2), Incus.get(m.incus).certificates} == before
      assert Incus.writes(m.incus) == []
    end

    test "replaces a restored certificate before that covers a project", %{m: m} do
      m = ready(m)
      stop(m)
      saved = save(m)
      m = start(m)
      put(m, @next)
      stop(m)

      # The disk and Incus come back from one moment, and `/run` is empty.
      restore(m, saved)
      m = restart(m, :machine)
      old = own(m)["fingerprint"]
      Incus.requests(m.incus)
      assert {:ok, %{state: "ready"}} = put(m, @next)
      assert whole!(m, 2) != old

      for {"PUT", path, body} <- Incus.writes(m.incus),
          path =~ old,
          do: assert(body["projects"] == [])
    end
  end

  describe "a stop after each step of" do
    # Right after the stop, and after the next start with the same list.
    defp survives(m, list, generation) do
      has = follow(m, nil)
      saved = save(m)
      names = interrupted(m, 0, &put(&1, list))

      for {name, count} <- Enum.with_index(names, 1), what <- [:program, :machine] do
        restore(m, saved)
        assert List.last(interrupted(m, count, &put(&1, list))) == name

        # Two certificates never work at the same time.
        covering = for %{"projects" => [_ | _]} = entry <- entries(m), do: entry
        assert length(covering) <= 1

        if length(entries(m)) > 1,
          do: assert(Enum.all?(covering, &(&1["fingerprint"] not in new(m, generation))))

        # The provider has only what is there.
        given = handover(m)

        assert given == nil or
                 given["client"] in for(entry <- entries(m), do: entry["fingerprint"])

        # The host acts on what was announced so far. Its provider stops with the machine.
        has = if what == :program, do: follow(m, has)
        m = restart(m, what)
        has = follow(m, has)
        assert has == handover(m)
        assert {:ok, %{state: "ready"}} = put(m, list)
        whole!(m, generation)
        assert follow(m, has) == handover(m)
        stop(m)
      end

      names
    end

    # What the provider runs with, after the host has looked for an announcement.
    defp follow(m, has),
      do: if(File.rm(Path.join(m.options.runtime, "changed")) == :ok, do: handover(m), else: has)

    # Without Incus the program can not go on with the comparison. The announcement is all.
    for {what, list, first} <- [
          {"for the provider", %{}, "give the provider its file"},
          {"away from the provider", @next, "take the file of the provider"}
        ] do
      test "a change #{what} is announced at the next start, also without Incus", %{m: m} do
        first = unquote(first)
        list = unquote(Macro.escape(list))
        m = if list == %{}, do: m, else: m |> ready() |> stop()
        has = follow(m, nil)
        saved = save(m)
        names = interrupted(m, 0, &put(&1, list))
        assert first in names and "announce the change" in names

        for {name, count} <- Enum.with_index(names, 1) do
          restore(m, saved)
          assert List.last(interrupted(m, count, &put(&1, list))) == name
          has = follow(m, has)
          if name == first, do: assert(has != handover(m))
          Incus.hook(m.incus, fn _, _ -> 500 end)
          m = restart(m)
          has = follow(m, has)
          assert has == handover(m)

          # And only once.
          m = restart(m)
          compare(m)
          refute File.exists?(Path.join(m.options.runtime, "changed"))
          stop(m)
          Incus.hook(m.incus, fn _, _ -> :ok end)
        end
      end
    end

    test "a refusal takes the certificate from the provider", %{m: m} do
      m = ready(m)
      has = follow(m, nil)
      assert has == handover(m) and has
      Incus.edit(m.incus, own(m)["fingerprint"], nil)
      stop(m)
      saved = save(m)
      look = &(&1 |> compare() |> Map.fetch!(:reason))
      # The first comparison is already the one at the start.
      m = start(m)
      assert look.(m) == :entry_removed
      stop(m)

      for step <- ["prepare the announcement", "take the file of the provider"] do
        restore(m, saved)
        stopped_at_start(m, step)
        has = follow(m, has)
        m = start(m)
        assert follow(m, has) == nil
        stop(m)
      end
    end

    # Kills the program at this step of its first comparison.
    defp stopped_at_start(m, step) do
      test = self()

      done = fn name ->
        if name == step do
          send(test, :stopped)
          Process.exit(List.last(Process.get(:"$callers", [self()])), :kill)
          Process.exit(self(), :kill)
        end
      end

      options = m.options |> Map.delete(:control) |> Map.put(:done, done) |> Map.to_list()
      start_supervised!({Keeper, options}, id: Keeper, restart: :temporary)
      assert_receive :stopped, 30_000
      stop(m)
    end

    defp new(m, generation),
      do: for({%{generation: ^generation} = pair, _} <- record(m).pairs, do: pair.fingerprint)

    test "the first certificate leads to one", %{m: m} do
      names = survives(m, %{}, 1)
      assert "POST /1.0/certificates" in names and "give the provider its file" in names
    end

    test "a replacement leads to the new one", %{m: m} do
      m = m |> ready() |> stop()
      names = survives(m, @next, 2)
      assert Enum.any?(names, &(&1 =~ "DELETE")) and "give the provider its file" in names
    end

    test "starting over leads to the new one", %{m: m} do
      m = m |> ready() |> stop()
      File.write!(Path.join(m.options.directory, "record.json"), "{}")
      names = survives(m, @next, 2)
      assert "remove the record" in names and "remove a pair" in names
    end

    test "a removal leads to nothing after the next one", %{m: m} do
      m = m |> ready() |> stop()
      follow(m, nil)
      saved = save(m)
      {:ok, names} = Agent.start_link(fn -> [] end)
      remove = fn done -> m.options |> Map.put(:done, done) |> Removal.run() end
      assert remove.(fn name -> Agent.update(names, &[name | &1]) end) == :ok

      for count <- 1..length(Agent.get(names, & &1)) do
        restore(m, saved)
        Disk.stopped(count, remove)
        assert remove.(fn _ -> :ok end) == :ok
        assert entries(m) == [] and File.ls!(m.options.directory) == []
        assert File.exists?(Path.join(m.options.runtime, "changed"))
        refute File.exists?(Path.join(m.options.runtime, "changing"))
        others!(m)
      end
    end
  end

  describe "a replacement is the way out of" do
    # The same generation is not enough. A higher one is.
    defp ends(m, reason) do
      assert %{state: "refused", reason: ^reason, projects: []} = compare(m)
      assert handover(m) == nil
      assert Enum.all?(entries(m), &(&1["projects"] == []))
      assert {:ok, %{reason: ^reason, projects: []}} = put(m, %{"revision" => 13})
      m = restart(m)
      assert {:ok, %{state: "ready"}} = put(m, %{"revision" => 14, "generation" => 2})
      whole!(m, 2)
    end

    test "an entry that is gone", %{m: m} do
      m = ready(m)
      Incus.edit(m.incus, own(m)["fingerprint"], nil)
      ends(m, :entry_removed)
    end

    test "an exchanged certificate", %{m: m} do
      m = ready(m)
      name = own(m)["name"]
      Incus.edit(m.incus, own(m)["fingerprint"], nil)
      Incus.add(m.incus, %{"name" => name, "restricted" => true, "projects" => ["agents"]})
      ends(m, :entry_exchanged)
    end

    test "a certificate that has ended", %{m: m} do
      m = ready(m)
      %{certificate: %{not_after: last}} = status(m)
      m = restart(m, :program, %{now: fn -> last end})

      assert %{state: "refused", reason: :not_valid, projects: [], certificate: certificate} =
               status(m)

      # The host can show when it ended.
      assert certificate.not_after == last
      assert own(m)["projects"] == [] and handover(m) == nil

      assert {:ok, %{state: "ready"}} = put(m, @next)
      assert whole!(m, 2)
    end

    for {what, damage} <- [
          record: "record.json",
          record_mode: :mode,
          key: "client.key",
          record_and_key: :both,
          pairs_gone: :gone
        ] do
      test "a damaged state: #{what}", %{m: m} do
        m = ready(m)
        damage(m, unquote(damage))
        Incus.edit(m.incus, own(m)["fingerprint"], %{"restricted" => false})
        before = Disk.snapshot(m.options.directory)
        assert %{state: "refused", reason: :state_damaged} = status = compare(m)
        # The numbers are known as long as the program runs, or from the record.
        assert %{revision: 12, generation: 1} = status
        refute is_map_key(status, :certificate)
        assert {:ok, %{reason: :state_damaged}} = put(m, %{"revision" => 13})
        assert Disk.snapshot(m.options.directory) == before
        assert handover(m) == nil

        # Its entry stays until then and covers nothing.
        assert %{"projects" => [], "restricted" => true} = own(m)
        ends(m, :state_damaged)
      end
    end

    # Of a state without a readable record and without a pair nobody knows the entry.
    defp damage(m, how) do
      [pair] = for "pair-" <> _ = name <- File.ls!(m.options.directory), do: name
      path = &Path.join(m.options.directory, &1)

      case how do
        :mode ->
          File.chmod!(path.("record.json"), 0o644)

        :both ->
          File.write!(path.("record.json"), "{}")
          File.rm!(path.(pair <> "/client.key"))

        :gone ->
          File.rm_rf!(path.(pair))

        "client.key" ->
          File.rm!(path.(pair <> "/client.key"))

        name ->
          File.write!(path.(name), "{}")
      end
    end

    test "a damaged record after a restart of the machine", %{m: m} do
      m = ready(m)
      stop(m)
      damage(m, "record.json")
      m = restart(m, :machine)
      # Without a list it waits. The entry covers nothing already.
      status = status(m)
      assert %{state: "waiting", projects: []} = status
      refute is_map_key(status, :revision)
      assert own(m)["projects"] == [] and handover(m) == nil
      assert {:ok, %{reason: :state_damaged}} = put(m)
      assert {:ok, %{state: "ready"}} = put(m, @next)
      whole!(m, 2)
    end

    test "a record that nothing is left of but a broken file", %{m: m} do
      m = ready(m)
      stop(m)
      damage(m, :gone)
      damage_record = Path.join(m.options.directory, "record.json")
      File.write!(damage_record, "{}")
      m = restart(m, :machine)
      # The first list says which generation the host has now, so only the next one is higher.
      assert {:ok, %{reason: :state_damaged}} = put(m, %{"generation" => 5})
      m = restart(m)
      assert %{reason: :state_damaged} = status(m)
      assert {:ok, %{state: "ready"} = status} = put(m, %{"revision" => 13, "generation" => 6})
      assert status.certificate.generation == 6
      assert [{%{generation: 6}, "accepted"}] = record(m).pairs
      # Nobody can know the old entry any more. A list has to revoke it.
      assert [%{"projects" => ["agents"]}, %{"projects" => ["agents"]}] = entries(m)
    end

    test "but not of a directory that others can use, which root has to repair", %{m: m} do
      m = ready(m)
      File.chmod!(m.options.directory, 0o755)
      assert {:ok, %{reason: :state_damaged}} = put(m, @next)
      assert own(m)["projects"] == []
      File.chmod!(m.options.directory, 0o700)
      assert %{state: "ready"} = compare(m)
      whole!(m, 2)
    end
  end

  test "if the disk takes no new pair, the old one covers nothing", %{m: m} do
    m = ready(m)
    # A directory in the place of the draft of the record.
    block = Path.join(m.options.directory, "record.json.new")
    File.mkdir!(block)

    log =
      capture_log(fn ->
        assert {:ok, %{state: "refused", reason: :state_damaged}} = put(m, @next)
      end)

    assert log =~ "Could not write the state"
    assert own(m)["projects"] == [] and handover(m) == nil

    File.rmdir!(block)
    assert %{state: "ready"} = compare(m)
    whole!(m, 2)
  end

  test "if the disk takes nothing, a list can still close a project", %{m: m} do
    m = ready(m)
    File.mkdir!(Path.join(m.options.directory, "record.json.new"))
    assert {:ok, %{projects: [], revision: 13}} = put(m, %{"revision" => 13, "projects" => []})
    assert own(m)["projects"] == []
    # An older list does not open it again.
    assert put(m) == {:error, :old_revision}
    m = restart(m)
    assert put(m) == {:error, :old_revision}
  end

  describe "a revoked fingerprint" do
    defp revoke(m, fingerprints, changes \\ %{}),
      do: put(m, Map.merge(%{"revision" => 13, "revoked" => fingerprints}, changes))

    test "of another such program is removed, also if it comes back", %{m: m} do
      m = ready(m)
      name = "exos-incus:" <> String.duplicate("b", 32)

      fingerprint =
        Incus.add(m.incus, %{"name" => name, "restricted" => true, "projects" => ["agents"]})

      [entry] = for %{"name" => ^name} = entry <- entries(m), do: entry
      assert {:ok, %{state: "ready"}} = revoke(m, [fingerprint])
      whole!(m, 1)
      Incus.change(m.incus, &%{&1 | certificates: &1.certificates ++ [entry]})
      assert %{state: "ready"} = compare(m)
      whole!(m, 1)
    end

    test "of a person, an unrestricted client, a server and nobody stays", %{m: m} do
      m = ready(m)
      name = "exos-incus:" <> String.duplicate("b", 32)

      for changes <- [
            %{"name" => "exos-incus", "restricted" => true},
            %{"name" => name, "restricted" => false},
            %{"name" => name, "restricted" => true, "type" => "server"}
          ],
          do: Incus.add(m.incus, changes)

      m = %{
        m
        | others:
            Incus.get(m.incus).certificates --
              [Enum.find(entries(m), &(&1["projects"] == ["agents"]))]
      }

      fingerprints =
        for entry <- m.others,
            String.starts_with?(entry["name"], "exos-incus"),
            do: entry["fingerprint"]

      # Those that a list may remove: restricted clients whose name starts like that of ExOS.
      spared =
        for entry <- m.others,
            entry["fingerprint"] in fingerprints,
            not (String.starts_with?(entry["name"], "exos-incus:") and entry["restricted"] and
                   entry["type"] == "client"),
            do: entry["fingerprint"]

      assert length(spared) == 4

      log =
        capture_log(fn ->
          assert {:ok, %{state: "ready"}} = revoke(m, spared ++ [String.duplicate("0", 64)])
        end)

      for fingerprint <- spared,
          do: assert(log =~ "Not removed, because it is not of ExOS: #{fingerprint}")

      whole!(m, 1)
      # It says so once and not every minute.
      refute capture_log(fn -> compare(m) end) =~ "Not removed"
    end

    test "of the program itself removes its entry until a higher generation", %{m: m} do
      m = ready(m)
      own = own(m)["fingerprint"]
      assert {:ok, %{state: "refused", reason: :entry_removed, projects: []}} = revoke(m, [own])
      assert own(m) == nil and handover(m) == nil
      assert %{reason: :entry_removed} = compare(m)
      assert %{reason: :entry_removed} = m |> restart() |> status()

      assert {:ok, %{state: "ready"}} =
               m |> restart() |> revoke([own], %{"revision" => 14, "generation" => 2})

      whole!(m |> restart(), 2)
    end

    test "of the present certificate with a higher generation just replaces it", %{m: m} do
      m = ready(m)
      assert {:ok, %{state: "ready"}} = revoke(m, [own(m)["fingerprint"]], %{"generation" => 2})
      whole!(m, 2)
    end

    test "is how an entry goes that was forgotten with the state directory", %{m: m} do
      m = ready(m)
      old = own(m)["fingerprint"]
      stop(m)

      for name <- File.ls!(m.options.directory),
          do: File.rm_rf!(Path.join(m.options.directory, name))

      m = start(m)
      assert %{state: "ready"} = status(m)
      assert length(entries(m)) == 2
      assert {:ok, _} = revoke(m, [old])
      assert whole!(m, 1) != old
    end
  end

  describe "the removal" do
    test "takes the entry and the files, and nothing of others", %{m: m} do
      m = ready(m)
      stop(m)
      Incus.edit(m.incus, own(m)["fingerprint"], %{"name" => "renamed by hand"})
      assert Removal.run(m.options) == :ok
      assert entries(m) == []
      others!(m)
      assert File.ls!(m.options.directory) == []
      assert Enum.sort(File.ls!(m.options.runtime)) == ["changed", "start"]
      # Again there is nothing to do.
      assert Removal.run(m.options) == :ok
    end

    test "works with a damaged record", %{m: m} do
      m = m |> ready() |> stop()
      File.write!(Path.join(m.options.directory, "record.json"), "{}")
      assert Removal.run(m.options) == :ok
      assert entries(m) == [] and File.ls!(m.options.directory) == []
    end

    test "keeps the files as long as Incus has the entry", %{m: m} do
      m = m |> ready() |> stop()
      before = File.ls!(m.options.directory)
      Incus.hook(m.incus, fn method, _ -> if method == "DELETE", do: 500, else: :ok end)
      assert {:error, {:incus_unavailable, "DELETE: 500"}} = Removal.run(m.options)
      assert File.ls!(m.options.directory) == before
      # But the provider can not start any more.
      assert handover(m) == nil
    end
  end

  test "a list that arrives during a pass ends it, and the newest one counts", %{m: m} do
    m = ready(m)
    test = self()

    # The first PUT waits until the test has handed over another list.
    Incus.hook(m.incus, fn method, _ ->
      if method == "POST" do
        send(test, {:waits, self()})
        receive do: (:go -> :ok)
      else
        :ok
      end
    end)

    first = Task.async(fn -> Keeper.put(m.keeper, signed(m, @next)) end)
    assert_receive {:waits, request}, 5_000

    second =
      Task.async(fn ->
        Keeper.put(m.keeper, signed(m, %{"revision" => 14, "generation" => 3}))
      end)

    # It is accepted while Incus still has not answered.
    wait_for(fn -> status(m).revision == 14 end)
    assert %{state: "refused", projects: ["agents"]} = status(m)
    Incus.hook(m.incus, fn _, _ -> :ok end)
    send(request, :go)

    # Both answers are about the newest list.
    for task <- [first, second],
        do: assert({:ok, %{state: "ready", revision: 14}} = Task.await(task, 30_000))

    whole!(m, 3)
  end

  describe "a list that arrives while Incus takes the last one" do
    # Adds a project with one list, and another one with the next while the first is written.
    defp two_lists(m, verdict \\ :ok) do
      test = self()
      for name <- ~w(two three), do: Incus.project(m.incus, name, %{"restricted" => "true"})

      Incus.hook(m.incus, fn method, _ ->
        if method == "PUT" do
          send(test, {:waits, self()})
          receive do: (:go -> verdict)
        else
          :ok
        end
      end)

      one = signed(m, %{"revision" => 13, "projects" => ~w(agents two)})
      two = signed(m, %{"revision" => 14, "projects" => ~w(agents three two)})
      first = Task.async(fn -> Keeper.put(m.keeper, one) end)
      assert_receive {:waits, request}, 5_000
      second = Task.async(fn -> Keeper.put(m.keeper, two) end)
      wait_for(fn -> status(m).revision == 14 end)
      Incus.hook(m.incus, fn _, _ -> :ok end)
      send(request, :go)

      for task <- [first, second] do
        assert {:ok, %{state: "ready", projects: ~w(agents three two)}} =
                 Task.await(task, 30_000)
      end
    end

    test "does not take the change of the program for one by hand", %{m: m} do
      m = ready(m)
      log = capture_log(fn -> two_lists(m) end)
      refute log =~ "by hand"
      refute is_map_key(status(m), :corrected)

      # It still knows one when there is one.
      Incus.edit(m.incus, own(m)["fingerprint"], %{"projects" => ["agents"]})
      assert %{corrected: %{kind: :projects}} = compare(m)
    end

    test "does not do so either if the answer of Incus was lost", %{m: m} do
      m = ready(m)
      refute capture_log(fn -> two_lists(m, :lost) end) =~ "by hand"
      refute is_map_key(status(m), :corrected)
    end

    test "does not hide a change by hand that was put back before it", %{m: m} do
      m = ready(m)
      Incus.edit(m.incus, own(m)["fingerprint"], %{"restricted" => false})
      log = capture_log(fn -> two_lists(m) end)
      assert log =~ "Corrected in Incus after a change by hand: restricted"
      assert %{corrected: %{kind: :restricted}} = status(m)
    end
  end

  test "what an earlier list wanted is not written any more", %{m: m} do
    m = ready(m)
    test = self()
    asked = :counters.new(1, [])

    # It waits where the pass finds the new entry and wants to note that.
    Incus.hook(m.incus, fn method, path ->
      if method == "POST", do: :counters.add(asked, 1, 1)

      if method == "GET" and path == "/1.0/certificates" and :counters.get(asked, 1) == 1 do
        :counters.add(asked, 1, 1)
        send(test, {:waits, self()})
        receive do: (:go -> :ok)
      else
        :ok
      end
    end)

    log =
      capture_log(fn ->
        first = Task.async(fn -> Keeper.put(m.keeper, signed(m, @next)) end)
        assert_receive {:waits, request}, 5_000
        list = signed(m, %{"revision" => 14, "generation" => 3})
        second = Task.async(fn -> Keeper.put(m.keeper, list) end)
        wait_for(fn -> status(m).revision == 14 end)
        send(request, :go)

        for task <- [first, second],
            do: assert({:ok, %{state: "ready"}} = Task.await(task, 30_000))
      end)

    refute log =~ "Could not write"
    whole!(m, 3)
  end

  test "the same list signed again never looks like a refusal", %{m: m} do
    m = ready(m)
    test = self()

    Incus.hook(m.incus, fn _, path ->
      if path == "/1.0/certificates" do
        send(test, {:waits, self()})
        receive do: (:go -> :ok)
      else
        :ok
      end
    end)

    list = signed(m, %{"issued_at" => Lists.now() - 1})
    put = Task.async(fn -> Keeper.put(m.keeper, list) end)
    assert_receive {:waits, request}, 5_000
    assert %{state: "ready"} = status(m)
    Incus.hook(m.incus, fn _, _ -> :ok end)
    send(request, :go)
    assert {:ok, %{state: "ready"}} = Task.await(put, 30_000)
  end

  test "the provider never has its file while the pair changes", %{m: m} do
    m = m |> ready() |> stop()
    runtime = m.options.runtime
    file = Path.join(runtime, "provider.json")
    test = self()
    done = fn name -> send(test, {name, File.exists?(file)}) end
    assert Handover.give(runtime, m.options.url, "f", "/somewhere", done) == :ok
    assert_received {"prepare the announcement", true}
    assert_received {"take the file of the provider", false}
    assert_received {"link the pair for the provider", false}
    assert_received {"give the provider its file", true}
    assert Handover.given(runtime) == "/somewhere"
  end

  test "each change for the provider is announced, and nothing else", %{m: m} do
    changed = Path.join(m.options.runtime, "changed")
    # As the host does before it starts the provider again.
    seen = fn -> File.rm(changed) == :ok end
    m = start(m)
    refute seen.()
    put(m)
    assert seen.()
    compare(m)
    put(m, %{"revision" => 13, "projects" => []})
    refute seen.()
    put(m, %{"revision" => 14, "generation" => 2})
    assert seen.()
    Incus.edit(m.incus, own(m)["fingerprint"], nil)
    compare(m)
    assert seen.()
    compare(m)
    refute seen.()
  end

  test "an announcement that fails is made by the next comparison", %{m: m} do
    m = start(m)
    changed = Path.join(m.options.runtime, "changed")

    for {change, reason} <- [
          {fn -> put(m) end, nil},
          {fn -> Incus.edit(m.incus, own(m)["fingerprint"], nil) end, :entry_removed}
        ] do
      # A directory in the place of the file.
      File.mkdir!(changed)

      log =
        capture_log(fn ->
          change.()
          assert %{state: "refused", reason: :state_damaged} = compare(m)
        end)

      assert log =~ "Could not write below the runtime directory"
      File.rmdir!(changed)
      assert Map.get(compare(m), :reason) == reason
      assert File.rm(changed) == :ok
    end
  end

  describe "if nothing can be written below the runtime directory, every project is closed:" do
    for what <- [:first_list, :replacement, :two_replacements, :damaged_record, :start_over],
        how <- [:announcement, :all] do
      test "#{what}, #{how}", %{m: m} do
        m = if unquote(what) == :first_list, do: start(m), else: ready(m)
        block(m, unquote(how))
        Incus.requests(m.incus)

        log =
          capture_log(fn ->
            change(m, unquote(what))
            closed!(m, unquote(how))
          end)

        assert log =~ "Could not write below the runtime directory"
        refute log =~ "change by hand"

        unblock(m, unquote(how))
        # The number of the generation is that of the last list or the next one.
        generation = Map.get(%{first_list: 1, two_replacements: 3}, unquote(what), 2)

        assert {:ok, %{state: "ready"}} =
                 put(m, %{"revision" => 11 + generation, "generation" => generation})

        whole!(m, generation)
      end
    end

    # A directory in the place of the file, which nobody removed yet.
    defp block(m, :announcement) do
      changed = Path.join(m.options.runtime, "changed")
      File.rm(changed)
      File.mkdir!(changed)
    end

    defp block(m, :all), do: File.chmod!(m.options.runtime, 0o500)
    defp unblock(m, :announcement), do: File.rmdir!(Path.join(m.options.runtime, "changed"))
    defp unblock(m, :all), do: File.chmod!(m.options.runtime, 0o700)

    defp change(m, :first_list), do: put(m)
    defp change(m, :replacement), do: put(m, @next)

    # The first of the two never reaches Incus, so the present entry is that of the oldest.
    defp change(m, :two_replacements) do
      Incus.hook(m.incus, fn _, _ -> :lost end)
      assert {:ok, %{reason: :incus_unavailable}} = put(m, @next)
      Incus.hook(m.incus, fn _, _ -> :ok end)
      put(m, %{"revision" => 14, "generation" => 3})
    end

    defp change(m, :damaged_record) do
      damage(m, "record.json")
      compare(m)
    end

    defp change(m, :start_over) do
      damage(m, "record.json")
      put(m, @next)
    end

    # Now and after the next comparison.
    defp closed!(m, how) do
      assert %{state: "refused", reason: :state_damaged, projects: [], skipped: []} = status(m)
      assert Enum.all?(entries(m), &(&1["projects"] == [] and &1["restricted"]))
      Incus.requests(m.incus)

      assert %{reason: :state_damaged, projects: []} = compare(m)
      assert Enum.all?(entries(m), &(&1["projects"] == []))
      # A change that waits for its announcement opens nothing in between.
      if how == :announcement, do: assert(Incus.writes(m.incus) == [])
    end
  end

  # Right after the POST the new entry is there, and the old one still has its projects.
  describe "a replacement never says that all is closed while an entry is open, if" do
    for directory <- [:directory, :runtime], how <- [:goes_on, :starts_again] do
      test "nothing can be written to the #{directory} after any step, and it #{how}", %{m: m} do
        m = m |> ready() |> stop()
        path = m.options[unquote(directory)]
        saved = save(m)
        names = interrupted(m, 0, &put(&1, @next))
        assert "POST /1.0/certificates" in names

        capture_log(fn ->
          reasons =
            for count <- 1..length(names) do
              restore(m, saved)
              m = blocked(m, unquote(how), count, fn -> File.chmod!(path, 0o500) end)
              reason = truthful!(m)
              compare(m)
              truthful!(m)

              File.chmod!(path, 0o700)
              assert {:ok, %{state: "ready"}} = put(m, @next)
              whole!(m, 2)
              stop(m)
              reason
            end

          # Otherwise this shows nothing.
          assert :state_damaged in reasons
        end)
      end
    end

    test "nothing on the disk names the entry any more", %{m: m} do
      m = ready(m)
      damage(m, :gone)
      File.write!(Path.join(m.options.directory, "record.json"), "{}")
      capture_log(fn -> assert %{reason: :state_damaged} = compare(m) end)
      truthful!(m)
    end

    test "Incus does not take the change that closes it", %{m: m} do
      m = m |> ready() |> stop()
      open = own(m)["fingerprint"]
      saved = save(m)
      names = interrupted(m, 0, &put(&1, @next))
      count = 1 + Enum.find_index(names, &(&1 == "POST /1.0/certificates"))
      restore(m, saved)

      block = fn ->
        File.chmod!(m.options.directory, 0o500)
        Incus.hook(m.incus, fn method, _ -> if method == "PUT", do: 500, else: :ok end)
      end

      capture_log(fn ->
        m = blocked(m, :goes_on, count, block)
        # Nobody may take this for closed.
        assert %{state: "refused", reason: :incus_unavailable, projects: ["agents"]} = status(m)
        assert %{"projects" => ["agents"]} = Enum.find(entries(m), &(&1["fingerprint"] == open))

        Incus.hook(m.incus, fn _, _ -> :ok end)
        assert %{reason: :state_damaged} = compare(m)
        truthful!(m)
        File.chmod!(m.options.directory, 0o700)
        assert %{state: "ready"} = compare(m)
        whole!(m, 2)
      end)
    end

    test "the new certificate cannot be read any more", %{m: m} do
      m = m |> ready() |> stop()
      saved = save(m)
      names = interrupted(m, 0, &put(&1, @next))
      count = 1 + Enum.find_index(names, &(&1 == "POST /1.0/certificates"))

      # The last request before it is the one that did not find the entry.
      for count <- 1..(count - 1),
          String.starts_with?(Enum.at(names, count - 1), "GET /1.0/certificates") do
        restore(m, saved)

        remove = fn ->
          %{pairs: pairs} = record(m)
          [new] = for {%{generation: 2} = pair, _} <- pairs, do: Pair.directory(pair)
          File.rm!(Path.join([m.options.directory, new, "client.crt"]))
        end

        capture_log(fn ->
          m = blocked(m, :goes_on, count, remove)
          assert truthful!(m) == :state_damaged
          assert {:ok, %{state: "ready"}} = put(m, %{"revision" => 14, "generation" => 3})
          whole!(m, 3)
          stop(m)
        end)
      end
    end

    # Calls `block` right after the operation number `count` of the replacement.
    defp blocked(m, :goes_on, count, block) do
      steps = :counters.new(1, [])
      armed = :atomics.new(1, [])
      once = :atomics.new(1, [])
      :atomics.put(once, 1, 1)

      done = fn _ ->
        :counters.add(steps, 1, :atomics.get(armed, 1))
        if :counters.get(steps, 1) == count and :atomics.exchange(once, 1, 0) == 1, do: block.()
      end

      m = start(m, %{done: done})
      :atomics.put(armed, 1, 1)
      put(m, @next)
      m
    end

    defp blocked(m, :starts_again, count, block) do
      interrupted(m, count, &put(&1, @next))
      block.()
      start(m)
    end

    defp truthful!(m) do
      %{projects: projects} = status = status(m)

      if status[:reason] == :state_damaged or projects == [],
        do: assert(Enum.all?(entries(m), &(&1["projects"] == [])), inspect(status))

      if status[:reason] == :state_damaged, do: assert(projects == [])
      status[:reason]
    end
  end

  test "a list is answered in time with the state so far", %{m: m} do
    m = m |> ready() |> restart(:program, %{answer: 1})
    test = self()

    Incus.hook(m.incus, fn method, _ ->
      if method == "PUT" do
        send(test, {:waits, self()})
        receive do: (:go -> :ok)
      else
        :ok
      end
    end)

    assert {:ok, status} = Keeper.put(m.keeper, signed(m, %{"revision" => 13, "projects" => []}))

    assert %{state: "refused", reason: :incus_unavailable, revision: 13, projects: ["agents"]} =
             status

    assert_receive {:waits, request}, 5_000
    Incus.hook(m.incus, fn _, _ -> :ok end)
    send(request, :go)
    wait_for(fn -> match?(%{state: "ready", projects: []}, status(m)) end)
  end

  defp wait_for(done?) do
    if not done?.() do
      Process.sleep(5)
      wait_for(done?)
    end
  end

  test "the private key is in no log, answer, request or file but its own", %{m: m} do
    {said, log} =
      with_log(fn ->
        m = ready(m)
        answers = [put(m, @next), compare(m)]
        requests = Incus.requests(m.incus)
        # A program that is killed with everything it knows.
        state = :sys.get_state(m.keeper)
        Incus.edit(m.incus, own(m)["fingerprint"], nil)
        {answers ++ [compare(m), put(m)], requests, state, handover(m)}
      end)

    [{pair, _}] = record(m).pairs
    path = Path.join([m.options.directory, Pair.directory(pair), "client.key"])
    said = log <> inspect(said, limit: :infinity, printable_limit: :infinity)

    contents =
      for name <- [:directory, :runtime],
          {file, {:regular, _, content}} <- Disk.snapshot(m.options[name]),
          Path.join(m.options[name], file) != path,
          not String.starts_with?(file, "pair/"),
          do: content

    for secret <- Lists.secrets(File.read!(path)),
        text <- [said | contents],
        do: assert(:binary.match(text, secret) == :nomatch)
  end
end
