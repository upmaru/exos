defmodule ExOS.IncusAccess.EntryTest do
  # It captures the log, which all tests share.
  use ExUnit.Case, async: false

  import ExOS.IncusAccess.Machine
  import ExUnit.CaptureLog

  alias ExOS.IncusAccess.Lists
  alias ExOS.IncusAccess.ScriptedIncus, as: Incus

  setup do
    {:ok, m: new()}
  end

  # Every helper checks after each step that the entries of others are the same.
  defp ready(m, changes \\ %{}) do
    m = start(m)
    assert {:ok, %{state: "ready"}} = put(m, changes)
    m = similar(m)
    Incus.requests(m.incus)
    m
  end

  describe "a first list" do
    test "leads to one restricted entry with its projects, and then the provider may start", %{
      m: m
    } do
      m = start(m)
      assert %{state: "waiting", projects: [], skipped: []} = status(m)
      # Before a list nothing is made.
      assert own(m) == nil and handover(m) == nil
      assert Incus.writes(m.incus) == []

      assert {:ok, status} = put(m)
      assert %{state: "ready", projects: ["agents"], skipped: [], revision: 12} = status

      assert %{"type" => "client", "restricted" => true, "projects" => ["agents"]} = own = own(m)
      assert "exos-incus:" <> <<_::binary-size(32)>> = own["name"]
      assert own["fingerprint"] == status.certificate.fingerprint

      assert handover(m) == %{
               "url" => m.options.url,
               "fingerprint" => Incus.get(m.incus).fingerprint,
               "client" => own["fingerprint"]
             }

      # The entry is there first and covers nothing. Its projects follow.
      assert [{"POST", _, %{"projects" => [], "restricted" => true}}, {"PUT", _, _}] =
               Incus.writes(m.incus)
    end

    test "is not asked for twice", %{m: m} do
      m = ready(m)
      before = {own(m), record(m), handover(m)}
      assert {:ok, %{state: "ready"}} = put(m)
      assert %{state: "ready"} = compare(m)
      assert {own(m), record(m), handover(m)} == before
      assert Incus.writes(m.incus) == []
    end

    test "is finished if the answer to the new entry was lost", %{m: m} do
      m = start(m)
      Incus.hook(m.incus, fn method, _ -> if method == "POST", do: :lost, else: :ok end)
      assert {:ok, %{state: "refused", reason: :incus_unavailable}} = put(m)
      assert [{_, "made"}] = record(m).pairs
      assert handover(m) == nil

      Incus.hook(m.incus, fn _, _ -> :ok end)
      assert %{state: "ready", projects: ["agents"]} = compare(m)
      assert [{_, "accepted"}] = record(m).pairs
      assert own(m)
    end
  end

  describe "a start" do
    test "of the machine takes all projects away before the provider may start", %{m: m} do
      m = ready(m)
      test = self()

      done = fn name ->
        if File.exists?(Path.join(m.options.runtime, "provider.json")),
          do: send(test, {:given, name, own(m)["projects"]})
      end

      m = restart(m, :machine, %{done: done})
      assert %{state: "waiting", projects: [], revision: 12, generation: 1} = status(m)
      assert own(m)["projects"] == []
      assert handover(m)
      # Nobody saw the file while a project was covered.
      refute_received {:given, _, [_ | _]}
      # It is no change by hand.
      refute is_map_key(status(m), :corrected)

      assert {:ok, %{state: "ready", projects: ["agents"]}} = put(m)
    end

    test "of the program goes on with the last list", %{m: m} do
      m = ready(m)
      before = {own(m), handover(m)}
      Incus.requests(m.incus)
      m = restart(m)
      assert %{state: "ready", projects: ["agents"], revision: 12} = status(m)
      assert {own(m), handover(m)} == before
      assert Incus.writes(m.incus) == []
    end

    test "with a list of a key that the seed has no longer waits", %{m: m} do
      m = ready(m)
      {_, other} = Lists.key("k2")
      seed(m, [{"macus", [other]}])
      m = restart(m)
      assert %{state: "waiting", projects: []} = status(m)
      assert own(m)["projects"] == []
    end
  end

  describe "projects" do
    test "that are missing or not restricted are left out until that is repaired", %{m: m} do
      Incus.project(m.incus, "open", %{"restricted" => "false"})
      names = ["agents", "default", "open", "none"]
      m = ready(m, %{"projects" => names}) |> restart()

      assert %{projects: ["agents"], skipped: skipped} = status(m)

      assert skipped == [
               %{project: "default", reason: :unrestricted},
               %{project: "none", reason: :missing},
               %{project: "open", reason: :unrestricted}
             ]

      assert own(m)["projects"] == ["agents"]

      Incus.project(m.incus, "open", %{"restricted" => "true"})
      Incus.project(m.incus, "none", %{"restricted" => "true"})
      Incus.project(m.incus, "agents", %{})
      status = compare(m)
      assert %{state: "ready", projects: ["none", "open"]} = status
      assert own(m)["projects"] == ["none", "open"]
      refute is_map_key(status, :corrected)
    end

    test "are restricted with every value that Incus takes for true", %{m: m} do
      values = %{"a" => "1", "b" => "yes", "c" => "on", "d" => "True", "e" => "0", "f" => "off"}
      for {name, value} <- values, do: Incus.project(m.incus, name, %{"restricted" => value})
      m = ready(m, %{"projects" => Map.keys(values)})
      assert %{projects: ["a", "b", "c", "d"], skipped: skipped} = status(m)
      assert skipped == for(name <- ["e", "f"], do: %{project: name, reason: :unrestricted})
    end

    test "of the next list replace those of the last one", %{m: m} do
      Incus.project(m.incus, "builds", %{"restricted" => "true"})
      m = ready(m)

      assert {:ok, %{projects: ["builds"]} = status} =
               put(m, %{"revision" => 13, "projects" => ["builds"]})

      refute is_map_key(status, :corrected)
      assert own(m)["projects"] == ["builds"]

      assert {:ok, %{state: "ready", projects: []}} =
               put(m, %{"revision" => 14, "projects" => []})

      assert own(m)["projects"] == []
    end

    test "that were deleted are missing, and that is no change by hand", %{m: m} do
      m = ready(m)
      Incus.drop(m.incus, "agents")
      m = %{m | others: Incus.get(m.incus).certificates -- [own_of(m)]}
      status = compare(m)
      assert %{projects: [], skipped: [%{project: "agents", reason: :missing}]} = status
      refute is_map_key(status, :corrected)
    end

    test "that were deleted while others changed are no change by hand either", %{m: m} do
      Incus.project(m.incus, "open", %{})
      m = ready(m, %{"projects" => ["agents", "open"]})
      Incus.drop(m.incus, "agents")
      m = %{m | others: Incus.get(m.incus).certificates -- [own_of(m)]}
      Incus.project(m.incus, "open", %{"restricted" => "true"})
      assert %{projects: ["open"]} = status = compare(m)
      refute is_map_key(status, :corrected)
    end

    test "that were renamed lose their new name, because nobody opened it", %{m: m} do
      m = ready(m)
      Incus.rename(m.incus, "agents", "agents2")
      m = %{m | others: Incus.get(m.incus).certificates -- [own_of(m)]}
      assert own(m)["projects"] == ["agents2"]
      assert %{projects: [], skipped: [%{project: "agents", reason: :missing}]} = compare(m)
      assert own(m)["projects"] == []
    end

    # The entries of others follow the project too.
    defp own_of(m) do
      %{certificate: %{fingerprint: fingerprint}} = status(m)
      Enum.find(Incus.get(m.incus).certificates, &(&1["fingerprint"] == fingerprint))
    end

    test "with any name that a list can have are asked for by exactly that name", %{m: m} do
      name = "A_1.b-" <> String.duplicate("x", 249)
      Incus.project(m.incus, name, %{"restricted" => "true"})
      m = start(m)
      assert {:ok, %{projects: [^name]}} = put(m, %{"projects" => [name]})
    end
  end

  describe "a change by hand is put back:" do
    test "each kind, and the status says when and what", %{m: m} do
      m = ready(m)
      %{"fingerprint" => fingerprint} = right = own(m)

      for {changes, kind} <- [
            {%{"projects" => ["agents", "default"]}, :projects},
            {%{"projects" => []}, :projects},
            {%{"name" => "other"}, :name},
            {%{"restricted" => false}, :restricted},
            {%{"type" => "server"}, :restricted},
            {%{"restricted" => false, "name" => "x", "projects" => []}, :restricted}
          ] do
        Incus.edit(m.incus, fingerprint, changes)
        {status, log} = with_log(fn -> compare(m) end)
        assert %{state: "ready", projects: ["agents"], corrected: %{kind: ^kind}} = status
        assert status.corrected.at == Lists.now()
        assert log =~ "Corrected in Incus after a change by hand: #{kind}"
        assert own(m) == right
      end
    end

    test "a project while the program waits for a list", %{m: m} do
      m = m |> ready() |> restart(:machine)
      Incus.edit(m.incus, own(m)["fingerprint"], %{"projects" => ["agents"]})
      assert %{state: "waiting", projects: [], corrected: %{kind: :projects}} = compare(m)
      assert own(m)["projects"] == []
    end

    test "but nobody can tell who did it while the program was stopped", %{m: m} do
      m = m |> ready() |> stop()
      Incus.edit(m.incus, own(m)["fingerprint"], %{"projects" => ["default"]})
      status = m |> start() |> status()
      assert %{state: "ready", projects: ["agents"]} = status
      refute is_map_key(status, :corrected)
    end

    test "but not a change of its own whose answer was lost", %{m: m} do
      Incus.project(m.incus, "builds", %{"restricted" => "true"})
      m = ready(m)
      Incus.hook(m.incus, fn method, _ -> if method == "PUT", do: :lost, else: :ok end)

      assert {:ok, %{reason: :incus_unavailable}} =
               put(m, %{"revision" => 13, "projects" => ["builds"]})

      assert own(m)["projects"] == ["builds"]
      Incus.hook(m.incus, fn _, _ -> :ok end)
      assert {:ok, %{state: "ready"} = status} = put(m, %{"revision" => 14})
      refute is_map_key(status, :corrected)
    end

    test "but a description stays", %{m: m} do
      m = ready(m)

      Incus.edit(m.incus, own(m)["fingerprint"], %{"description" => "mine", "restricted" => false})

      compare(m)
      assert %{"description" => "mine", "restricted" => true} = own(m)
    end
  end

  test "an ETag that no longer fits is read again", %{m: m} do
    m = ready(m)
    fingerprint = own(m)["fingerprint"]
    Incus.edit(m.incus, fingerprint, %{"projects" => []})
    counter = :counters.new(1, [])

    # Somebody else writes between the reading and the writing.
    Incus.hook(m.incus, fn method, _ ->
      if method == "PUT" and :counters.get(counter, 1) == 0 do
        :counters.add(counter, 1, 1)
        Incus.edit(m.incus, fingerprint, %{"description" => "changed", "projects" => ["default"]})
      end

      :ok
    end)

    assert %{state: "ready", projects: ["agents"]} = compare(m)
    assert %{"description" => "changed", "projects" => ["agents"]} = own(m)
    assert [{"PUT", _, _}, {"PUT", _, _}] = Incus.writes(m.incus)
  end

  describe "an entry that is gone" do
    test "stays gone, also after a restart, until the owner asks", %{m: m} do
      m = ready(m)
      Incus.edit(m.incus, own(m)["fingerprint"], nil)
      assert %{state: "refused", reason: :entry_removed, projects: []} = compare(m)
      assert handover(m) == nil
      assert {:ok, %{reason: :entry_removed}} = put(m, %{"revision" => 13})

      m = restart(m)
      assert %{state: "refused", reason: :entry_removed} = status(m)
      m = restart(m, :machine)
      assert {:ok, %{reason: :entry_removed}} = put(m, %{"revision" => 13})
      assert own(m) == nil and handover(m) == nil
      assert Incus.writes(m.incus) == []

      assert {:ok, %{state: "ready"}} = put(m, %{"revision" => 14, "generation" => 2})
      assert own(m)["fingerprint"] == handover(m)["client"]
    end
  end

  describe "an exchanged certificate" do
    # As the provider can do with its own certificate.
    defp exchange(m) do
      own = own(m)
      Incus.edit(m.incus, own["fingerprint"], nil)
      Incus.add(m.incus, Map.take(own, ~w(name type restricted projects description)))
    end

    test "is removed, and the owner has to ask for a new one", %{m: m} do
      m = ready(m)
      exchange(m)
      assert %{state: "refused", reason: :entry_exchanged, projects: []} = compare(m)
      assert own(m) == nil and handover(m) == nil
      # The reason stays while the program runs. After that the entry is just gone.
      assert %{reason: :entry_exchanged} = compare(m)
      assert %{reason: :entry_removed} = m |> restart() |> status()
      assert own(m) == nil
    end

    test "is removed together with the right one, if both are there", %{m: m} do
      m = ready(m)
      Incus.add(m.incus, %{"name" => own(m)["name"], "restricted" => true})
      assert %{reason: :entry_exchanged} = compare(m)
      assert entries(m) == []
    end

    test "is removed before Incus was known to have the entry", %{m: m} do
      m = start(m)
      Incus.hook(m.incus, fn method, _ -> if method == "POST", do: :lost, else: :ok end)
      put(m)
      Incus.hook(m.incus, fn _, _ -> :ok end)
      exchange(m)
      assert %{reason: :entry_exchanged} = compare(m)
      m = restart(m)
      assert %{reason: :entry_removed} = status(m)
      assert own(m) == nil
    end
  end

  describe "Incus" do
    test "that does not answer is asked again", %{m: m} do
      m = ready(m)
      :ok = Incus.stop(m.incus)
      status = compare(m)
      assert %{state: "refused", reason: :incus_unavailable, projects: ["agents"]} = status
      # The provider asks this Incus as well. Its credentials are still right.
      assert handover(m)
      :ok = Incus.resume(m.incus)
      assert %{state: "ready"} = compare(m)
    end

    test "that refuses or answers nonsense changes nothing here", %{m: m} do
      m = ready(m)
      before = {own(m), record(m)}
      Incus.hook(m.incus, fn _, path -> if path =~ "certificates", do: 500, else: :ok end)
      assert %{reason: :incus_unavailable} = compare(m)
      Incus.hook(m.incus, fn _, path -> if path =~ "projects", do: 403, else: :ok end)
      assert %{reason: :incus_unavailable} = compare(m)
      Incus.hook(m.incus, fn _, _ -> :ok end)
      Incus.change(m.incus, &%{&1 | auth: "untrusted"})
      assert %{reason: :incus_unavailable} = compare(m)
      assert {own(m), record(m)} == before
      assert Incus.writes(m.incus) == []
    end

    test "that serves another certificate is passed on", %{m: m} do
      m = ready(m)

      tls =
        :public_key.pkix_test_root_cert(~c"new", key: {:namedCurve, :secp384r1}, digest: :sha384)

      port = Incus.serve(tls)
      new = Incus.fingerprint(tls.cert)
      Incus.change(m.incus, &%{&1 | fingerprint: new, address: "127.0.0.1:#{port}"})
      m = restart(m, :program, %{url: "https://127.0.0.1:#{port}"})
      assert %{state: "ready"} = status(m)
      assert %{"fingerprint" => ^new} = handover(m)
    end
  end

  test "it only ever asks for certificates and projects", %{m: m} do
    m = start(m)
    put(m)
    Incus.edit(m.incus, own(m)["fingerprint"], %{"projects" => []})
    compare(m)

    for {method, path, _} <- Incus.requests(m.incus) do
      assert path == "/1.0" or path =~ ~r"\A/1.0/(certificates|projects)(/|\z)"
      assert method == "GET" or path =~ ~r"\A/1.0/certificates(/[0-9a-f]{64})?\z"
    end
  end
end
