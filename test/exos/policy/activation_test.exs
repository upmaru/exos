defmodule ExOS.Policy.ActivationTest do
  use ExOS.DataCase

  import ExOS.PolicyFixtures
  import ExUnit.CaptureLog

  alias ExOS.Capability.Governance
  alias ExOS.Journal
  alias ExOS.Journal.{Entry, Writer}
  alias ExOS.Policy.{Namespaces, Revision, Store}

  @host "host"
  @targets ["one", "two"]

  setup do
    start_supervised!({Store, mode: :baseline, issuer: "macus", target: @host})
    :ok
  end

  defp bytes(kind, revision, grants) do
    fields(kind, %{"target" => @host, "revision" => revision, "grants" => grants})
    |> Jason.encode!()
  end

  defp baseline(revision, names) do
    grant = open_grant(%{"targets" => @targets, "namespaces" => names})
    grants = [grant, %{grant | "id" => "also", "targets" => ["one"]}]
    Store.activate(bytes("baseline", revision, grants))
  end

  defp owner(revision, grants) do
    document = bytes("owner_grants", revision, grants)
    Store.activate_owner_grants(document, "owner", %{gateway: "macus"})
  end

  defp entries do
    Repo.all(from e in Entry, where: e.kind == "policy", order_by: e.sequence)
  end

  defp changes do
    for entry <- entries(), entry.namespace != nil do
      assert entry.content_sha256 == nil
      {entry.target, entry.namespace, Journal.metadata(entry)["event"]}
    end
  end

  test "opens and closes once per target, even with overlapping grants" do
    for {revision, names, expected} <- [
          {1, ["api"], [{"api", "namespace_opened"}]},
          {2, ["api", "web"], [{"web", "namespace_opened"}]},
          {3, ["web"], [{"api", "namespace_closed"}]},
          {4, ["api"], [{"api", "namespace_opened"}, {"web", "namespace_closed"}]},
          {5, ["api"], []},
          {6, [], [{"api", "namespace_closed"}]}
        ] do
      before = length(changes())
      assert {:ok, :activated} = baseline(revision, names)
      assert {:ok, :unchanged} = baseline(revision, names)
      additions = Enum.drop(changes(), before)

      assert Enum.sort(additions) ==
               for(target <- @targets, {name, event} <- expected, do: {target, name, event})
    end

    assert Enum.count(entries(), &is_nil(&1.namespace)) == 6
    assert Enum.all?(entries(), &(&1.principal == "system:exos" and is_nil(&1.gateway)))
    assert {:ok, _} = Journal.verify_chain()
  end

  test "only a change to the principals on that target and namespace changes access" do
    assert {:ok, :activated} = baseline(1, ["api", "web"])
    first = grant(%{"targets" => @targets, "namespaces" => ["api"]})
    also = %{first | "id" => "also", "targets" => ["one"]}
    assert {:ok, :activated} = owner(1, [first, also])
    assert {:ok, :unchanged} = owner(1, [first, also])
    smaller = put_in(first, ["limits", "cpu"], 2)
    assert {:ok, :activated} = owner(2, [smaller, also])
    assert {:ok, :activated} = owner(3, [smaller])
    extra = %{also | "principals" => ["agent:build"]}
    assert {:ok, :activated} = owner(4, [extra, smaller])
    assert {:ok, :activated} = owner(5, [extra])
    before = entries()
    assert {:error, {:outside_baseline, _}} = owner(6, [%{extra | "namespaces" => ["other"]}])
    assert entries() == before

    access =
      for entry <- entries(),
          entry.namespace && Journal.metadata(entry)["event"] == "namespace_access" do
        assert entry.namespace == "api"
        assert entry.principal == "owner"
        assert entry.gateway == "macus"
        assert is_nil(entry.content_sha256)
        metadata = Journal.metadata(entry)
        assert metadata["added_more"] == 0
        assert metadata["removed_more"] == 0
        {entry.target, metadata["added"], metadata["removed"]}
      end

    assert [
             {"one", ["agent:claude"], []},
             {"two", ["agent:claude"], []},
             {"one", ["agent:build"], []},
             {"one", [], ["agent:claude"]},
             {"two", [], ["agent:claude"]}
           ] == access
  end

  test "grants with no principal or no operation add nobody" do
    assert {:ok, :activated} = baseline(1, ["api"])
    first = grant(%{"targets" => @targets, "namespaces" => ["api"]})
    no_operation = %{first | "operations" => []}
    no_principal = %{first | "id" => "other", "principals" => []}
    assert {:ok, :activated} = owner(1, [no_operation, no_principal])
    assert changes() == [{"one", "api", "namespace_opened"}, {"two", "api", "namespace_opened"}]
  end

  test "lists the first 32 distinct additions and removals separately and counts the rest" do
    assert {:ok, :activated} = baseline(1, ["api"])
    # Both lists in the same entry can have 32 principals of 256 bytes each.
    old = for i <- 1..35, do: String.pad_trailing("agent:old#{i}", 256, "a")
    new = for i <- 1..34, do: String.pad_trailing("agent:new#{i}", 256, "b")

    change = fn people ->
      grant(%{
        "targets" => ["one"],
        "namespaces" => ["api"],
        "principals" => ["agent:keep" | people]
      })
    end

    assert {:ok, :activated} = owner(1, [change.(old)])
    assert {:ok, :activated} = owner(2, [change.(new)])
    entry = List.last(entries())
    assert byte_size(entry.metadata) > 16_384
    last = Journal.metadata(entry)
    assert last["event"] == "namespace_access"
    assert last["added"] == Enum.take(Enum.sort(new), 32)
    assert last["removed"] == Enum.take(Enum.sort(old), 32)
    assert last["added_more"] == 2
    assert last["removed_more"] == 3
    assert {:ok, _} = Journal.verify_chain()
  end

  test "a baseline expiring on its first change stops before the next pair" do
    stop_supervised!(Store)
    time = :atomics.new(1, [])
    clock = fn -> :atomics.get(time, 1) end
    start_supervised!({Store, mode: :baseline, issuer: "macus", target: @host, clock: clock})
    assert {:ok, :activated} = baseline(1, ["api"])
    before = entries()
    targets = for i <- 1..16, do: "host-#{i}"
    names = for i <- 1..16, do: "sample-#{i}"
    many = open_grant(%{"targets" => targets, "namespaces" => names})

    document =
      fields("baseline", %{
        "target" => @host,
        "revision" => 2,
        "expires_at" => 1,
        "grants" => [many]
      })

    count = on_change(fn -> :atomics.put(time, 1, 1) end)
    assert {:error, :policy_not_valid} = Store.activate(Jason.encode!(document))
    assert count.() == 1
    assert entries() == before
    assert Repo.aggregate(Revision, :count) == 1
    assert {:ok, :activated} = baseline(2, [])
    assert {:ok, _} = Journal.verify_chain()
  end

  defp record_changes(previous, current, check) do
    attrs = %{
      kind: "policy",
      target: @host,
      principal: if(current.kind == :owner_grants, do: "owner", else: "system:exos"),
      metadata: %{"event" => Atom.to_string(current.kind)}
    }

    with {:ok, activation} <- Journal.append_in_transaction(attrs, System.os_time(:millisecond)),
         :ok <- Namespaces.record(previous, current, activation, check),
         do: {:ok, activation}
  end

  test "indexing either revision checks between grants even for a single overlapping pair" do
    grants =
      for i <- 1..12 do
        grant(%{
          "id" => "access-#{i}",
          "principals" => ["agent:#{i}"],
          "targets" => ["one"],
          "namespaces" => ["api"]
        })
      end

    many = document("owner_grants", %{"grants" => grants})
    empty = document("owner_grants", %{"grants" => []})

    for {before, current} <- [{empty, many}, {many, empty}] do
      calls = :atomics.new(1, [])

      # Checking only the target and namespace would finish in two calls.
      check = fn ->
        if :atomics.add_get(calls, 1, 1) >= 4, do: {:error, :assertion_expired}, else: :ok
      end

      assert {:error, :assertion_expired} =
               Writer.run(fn -> record_changes(before, current, check) end)

      assert :atomics.get(calls, 1) == 4
      assert entries() == []
    end
  end

  test "losing the writer's caller after one insert rolls back and releases the writer" do
    grant = open_grant(%{"targets" => @targets, "namespaces" => ["api"]})
    current = document("baseline", %{"target" => @host, "grants" => [grant]})
    parent = self()
    ref = make_ref()

    count =
      on_change(fn ->
        send(parent, {ref, self()})

        receive do
          ^ref -> :ok
        after
          5_000 -> :timeout
        end
      end)

    caller = Task.async(fn -> Writer.run(&record_changes(nil, current, &1)) end)
    assert_receive {^ref, writer}, 5_000
    Task.shutdown(caller, :brutal_kill)
    send(writer, ref)
    assert {:ok, []} = Writer.run(fn -> {:ok, entries()} end)
    assert Process.whereis(Writer) == writer
    assert count.() == 1
    assert {:ok, :activated} = baseline(1, ["api"])
    assert {:ok, _} = Journal.verify_chain()
  end

  test "a baseline names namespaces even when a grant lists no operations" do
    grant = open_grant(%{"targets" => ["one"], "namespaces" => ["api"], "operations" => []})
    assert {:ok, :activated} = Store.activate(bytes("baseline", 1, [grant]))
    assert changes() == [{"one", "api", "namespace_opened"}]
  end

  test "the writer stops a comparison when the original commit deadline passes" do
    names = for i <- 1..16, do: "sample-#{i}"
    grant = open_grant(%{"targets" => @targets, "namespaces" => names})
    baseline = document("baseline", %{"target" => @host, "grants" => [grant]})

    # Leave time for a busy runner to start the job and insert the first pair.
    # A pause after that insert crosses the 2.5 s commit deadline.
    count = on_change(fn -> Process.sleep(2_550) end)

    job = &record_changes(nil, baseline, &1)
    assert {:error, :journal_unavailable} = Writer.run(job, start_within: 1_500, timeout: 3_500)
    assert count.() == 1
    assert entries() == []
    assert {:ok, :activated} = baseline(1, ["api"])
    assert {:ok, _} = Journal.verify_chain()
  end

  test "an owner deadline during a withdrawal rolls back even the first pair" do
    assert {:ok, :activated} = baseline(1, ["api"])
    grants = [grant(%{"targets" => @targets, "namespaces" => ["api"]})]
    assert {:ok, :activated} = owner(1, grants)
    before = entries()
    policy = Store.current()
    document = bytes("owner_grants", 2, [])
    deadline = System.os_time(:millisecond) + 1_500

    count =
      on_change(fn -> Process.sleep(max(deadline - System.os_time(:millisecond), 0) + 10) end)

    request = %{gateway: "macus", deadline: deadline}
    assert {:error, :assertion_expired} = Store.activate_owner_grants(document, "owner", request)
    assert count.() == 1
    assert Store.current() == policy
    assert entries() == before
    assert Repo.aggregate(Revision, :count) == 2
    assert {:ok, :activated} = owner(2, [])
    assert {:ok, _} = Journal.verify_chain()
  end

  defp on_change(fun) do
    count = :atomics.new(1, [])
    id = make_ref()

    observe = fn _, _, %{query: query, params: params}, _ ->
      changed = fn value -> value == "api" or match?("sample-" <> _, value) end

      if query =~ ~s(INSERT INTO "journal_entries") and Enum.any?(params, changed) and
           :atomics.add_get(count, 1, 1) == 1,
         do: fun.()
    end

    :ok = :telemetry.attach(id, [:ex_os, :repo, :query], observe, nil)
    on_exit(fn -> :telemetry.detach(id) end)
    fn -> :atomics.get(count, 1) end
  end

  test "a new installation starts with no earlier namespaces, even on returning to a host" do
    assert {:ok, :activated} = baseline(1, ["api", "old"])
    before = length(changes())

    for target <- ["other", @host] do
      stop_supervised!(Store)
      start_supervised!({Store, mode: :baseline, issuer: "macus", target: target})
    end

    assert {:ok, :activated} = baseline(2, ["api"])

    assert Enum.drop(changes(), before) ==
             for(target <- @targets, do: {target, "api", "namespace_opened"})

    assert {:ok, _} = Journal.verify_chain()
  end

  for kind <- [:baseline, :owner_grants] do
    test "damage to cached #{kind} stops admission and cannot be bypassed by another activation" do
      assert {:ok, :activated} = baseline(1, ["api"])
      grants = [grant(%{"targets" => @targets, "namespaces" => ["api"]})]
      assert {:ok, :activated} = owner(1, grants)
      assert {:ok, _} = admit()
      prior = entries()
      kind = unquote(kind)
      damaged = from r in Revision, where: r.kind == ^kind
      assert {1, _} = Repo.update_all(damaged, set: [document: "{"])
      assert {:error, :policy_untrusted} = revoke(kind)
      assert {:error, :policy_untrusted} = Store.current()
      assert {:error, :policy_untrusted} = Store.snapshot()

      assert {:error, {:policy, :unavailable, %{"policy_reason" => "policy_untrusted"}}} =
               admit()

      assert {:error, :policy_untrusted} = baseline(2, ["new"])
      assert {:error, :policy_untrusted} = owner(2, [])
      assert {:error, :policy_untrusted} = baseline(1, ["api"])
      assert {:error, :policy_untrusted} = Store.current()
      assert entries() == prior
      assert Repo.aggregate(Revision, :count) == 2
    end
  end

  defp admit do
    resolved = %{request: plan(%{target: "one", namespace: "api"})}
    Writer.run(fn -> Governance.admit(%{governed: true}, resolved, nil, 0) end)
  end

  test "debug logging omits the owner, the namespace and the agent in a change" do
    owner = "marked-owner"
    scope = %{"targets" => @targets, "namespaces" => ["marked-space"]}
    common = %{"target" => @host}

    baseline =
      fields(
        "baseline",
        Map.merge(common, %{"owners" => [owner], "grants" => [open_grant(scope)]})
      )

    change = grant(Map.put(scope, "principals", ["agent:marked"]))

    document =
      fields("owner_grants", Map.merge(common, %{"issuer" => owner, "grants" => [change]}))

    assert {:ok, :activated} = Store.activate(Jason.encode!(baseline))
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log([level: :debug], fn ->
        Logger.configure(level: :debug)

        assert {:ok, :activated} =
                 Store.activate_owner_grants(Jason.encode!(document), owner, %{gateway: "macus"})

        Logger.configure(level: level)
      end)

    assert log =~ "SELECT"
    refute log =~ "marked"
    assert %{"added" => ["agent:marked"]} = Journal.metadata(List.last(entries()))
  end

  defp revoke(:baseline), do: baseline(2, [])
  defp revoke(:owner_grants), do: owner(2, [])

  for kind <- [:baseline, :owner_grants] do
    test "a missing second namespace entry rolls back the entire #{kind} activation" do
      assert {:ok, :activated} = baseline(1, ["api"])
      grants = [grant(%{"targets" => @targets, "namespaces" => ["api"]})]
      assert {:ok, :activated} = owner(1, grants)
      assert {:ok, before} = Store.current()
      journal = entries()

      Repo.query!("""
      CREATE TRIGGER block_second BEFORE INSERT ON journal_entries
      WHEN NEW.kind = 'policy' AND NEW.target = 'two' AND NEW.namespace IS NOT NULL
      BEGIN SELECT RAISE(IGNORE); END
      """)

      assert {:error, :policy_unavailable} = revoke(unquote(kind))
      assert Store.current() == {:ok, before}
      assert Repo.aggregate(Revision, :count) == 2
      assert entries() == journal
      Repo.query!("DROP TRIGGER block_second")
      assert {:ok, :activated} = revoke(unquote(kind))
      assert length(entries()) == length(journal) + 3
      assert {:ok, _} = Journal.verify_chain()
    end
  end
end
