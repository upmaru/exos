defmodule ExOS.NormalsTest do
  @moduledoc "The record of an approved normal, its entries and what replay makes of them."
  use ExOS.DataCase

  import ExOS.JournalFixtures, only: [cut!: 4, documents: 0, execution: 3, tip: 0]
  import ExOS.NormalFixtures

  alias ExOS.{CanonicalJSON, Journal, Lifecycle, Normals, UUIDv7}
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Checkpoint, Cut, Entry, Marker, Replay, Writer}
  alias ExOS.Normals.{Document, Normal}

  @refused {:error, :journal_unavailable}
  @digest String.duplicate("a", 64)

  defp rows, do: Repo.all(from n in Normal, order_by: n.set_sequence)
  defp states, do: for(n <- rows(), do: {n.revision, n.current_state, n.lock_version})
  defp entries, do: Repo.all(from e in Entry, order_by: e.sequence)

  # Neither the rows nor the journal changed.
  defp unchanged(fun) do
    before = {rows(), entries()}
    result = fun.()
    assert {rows(), entries()} == before
    result
  end

  # Replay finds the rows as they are, and makes the same ones from nothing.
  defp replayed do
    expected = rows()
    assert {:ok, _} = Replay.verify()
    Repo.delete_all(Normal)
    assert {:ok, _} = Replay.rebuild()
    assert rows() == expected
  end

  describe "a revision" do
    test "is active until the next one replaces it, in one entry" do
      assert {:ok, %{revision: 1, current_state: "active"} = first} = set(key(), 0)
      assert Normals.active(key()) == first
      before = tip()
      assert {:ok, %{revision: 2} = second} = set(key(), 1, limits(3))
      assert tip() == before + 1
      assert Normals.active(key()) == second

      assert states() == [{1, "replaced", 2}, {2, "active", 1}]

      assert [%{ended_sequence: sequence}, %{set_sequence: sequence, ended_sequence: nil}] =
               rows()

      assert sequence == tip()
      assert hd(rows()).instance == first.instance
      replayed()
    end

    test "is active until somebody withdraws it" do
      {:ok, _} = set(key(), 0)
      assert {:ok, %{revision: 1, current_state: "withdrawn"} = ended} = withdraw(key(), 1)
      assert Normals.active(key()) == nil
      assert rows() == [ended]
      assert {ended.lock_version, ended.ended_sequence} == {2, tip()}
      replayed()
    end

    test "keeps its number for itself after a withdrawal" do
      {:ok, _} = set(key(), 0)
      {:ok, _} = withdraw(key(), 1)
      assert unchanged(fn -> set(key(), 1) end) == {:error, :normal_changed}
      assert {:ok, %{revision: 2}} = set(key(), 0)
      assert states() == [{1, "withdrawn", 2}, {2, "active", 1}]
      replayed()
    end

    test "does not move once it ended" do
      {:ok, _} = set(key(), 0)
      {:ok, _} = set(key(), 1)
      {:ok, _} = withdraw(key(), 2)
      entry = fn _ -> flunk("an ended revision moved") end

      for normal <- rows(), name <- ~w(replace withdraw) do
        move = fn -> Writer.run(fn -> Lifecycle.move(normal, name, entry) end) end
        assert unchanged(move) == {:error, :invalid_transition}
      end

      assert Enum.map(rows(), & &1.current_state) == ["replaced", "withdrawn"]
    end

    test "changes only for a caller who saw the active one" do
      for base <- [1, 2], do: assert(unchanged(fn -> set(key(), base) end) == changed())
      for base <- [0, 1], do: assert(unchanged(fn -> withdraw(key(), base) end) == changed())
      {:ok, _} = set(key(), 0)
      {:ok, _} = set(key(), 1)

      for base <- [0, 1, 3, nil] do
        assert unchanged(fn -> set(key(), base) end) == changed()
        assert unchanged(fn -> withdraw(key(), base) end) == changed()
      end
    end

    defp changed, do: {:error, :normal_changed}

    test "is replaced once, by whoever is first" do
      {:ok, _} = set(key(), 0)
      set = fn n -> Task.async(fn -> set(key(), 1, limits(n)) end) end
      withdraw = fn _ -> Task.async(fn -> withdraw(key(), 1) end) end
      results = Enum.map(1..4, set) ++ Enum.map(1..4, withdraw)
      results = Task.await_many(results)
      assert [{:ok, _}] = Enum.filter(results, &match?({:ok, _}, &1))
      assert Enum.count(results, &(&1 == changed())) == 7
      assert tip() == 2
      replayed()
    end

    test "that the caller read in another state or version is not moved" do
      {:ok, normal} = set(key(), 0)
      entry = fn _ -> flunk("an entry for a change that was refused") end

      for change <- [[current_state: "withdrawn"], [lock_version: 9]] do
        Repo.update_all(Normal, set: change)
        move = fn -> Writer.run(fn -> Lifecycle.move(normal, "replace", entry) end) end
        assert unchanged(move) == {:error, :state_changed}
        # And no change starts from a row that the journal does not have.
        assert unchanged(fn -> set(key(), 1) end) == @refused
        assert unchanged(fn -> withdraw(key(), 1) end) == @refused
        assert_raise RuntimeError, fn -> Normals.active(key()) end
        Repo.update_all(Normal, set: Keyword.take(Map.to_list(normal), Keyword.keys(change)))
      end
    end

    test "moves only together with its entry" do
      {:ok, _} = set(key(), 0)

      for {table, when_} <- [
            {"journal_entries", "BEFORE INSERT ON journal_entries"},
            {"approved_normals", "BEFORE INSERT ON approved_normals"},
            {"approved_normals", "BEFORE UPDATE OF ended_sequence ON approved_normals"}
          ] do
        Repo.query!("CREATE TRIGGER full #{when_} BEGIN SELECT RAISE(ABORT, 'no space'); END")
        assert unchanged(fn -> set(key(), 1) end) == @refused, table
        # A withdrawal inserts no row.
        unless when_ =~ "INSERT ON approved",
          do: assert(unchanged(fn -> withdraw(key(), 1) end) == @refused)

        Repo.query!("DROP TRIGGER full")
      end
    end

    test "changes only in a write of the journal writer" do
      {:ok, _} = set(key(), 0)

      for run <- [& &1.(), &Repo.transact/1], {key, base} <- [{key(), 1}, {other(), 0}] do
        set = fn -> Normals.set(key, limits(), [], change(base)) end
        assert unchanged(fn -> run.(set) end) == @refused
      end

      assert unchanged(fn -> Normals.withdraw(key(), change(1)) end) == @refused
    end

    defp other, do: key(%{"namespace" => "api"})

    test "is undone with the rest of a larger write" do
      {:ok, _} = set(key(), 0)

      write = fn ->
        {:ok, _} = Normals.set(key(), limits(3), [], change(1))
        {:ok, _} = Normals.withdraw(key(), change(2))
        {:error, :decision_failed}
      end

      assert unchanged(fn -> Writer.run(write) end) == {:error, :decision_failed}
    end
  end

  describe "for each agent, namespace, operation and target" do
    # The same limits, in one other thing each.
    defp keys do
      others = %{
        "gateway" => "other",
        "principal" => "agent:test",
        "target" => "tgt_other",
        "namespace" => "api",
        "operation" => "other_create"
      }

      [key() | for({field, value} <- others, do: key(%{field => value}))]
    end

    test "there is one, with a digest of its own" do
      for key <- keys(), do: assert({:ok, %{revision: 1}} = set(key, 0))
      assert length(rows()) == 6
      assert rows() |> Enum.uniq_by(& &1.digest) |> length() == 6
      {:ok, _} = withdraw(key(), 1)
      assert Normals.active(key()) == nil
      for key <- tl(keys()), do: assert(%{revision: 1} = Normals.active(key))
      replayed()
    end

    test "the database refuses a second active one" do
      {:ok, normal} = set(key(), 0)
      {:ok, _} = set(key(%{"target" => "tgt_other"}), 0)
      second = %{normal | id: UUIDv7.generate(), revision: 2}
      assert_raise Ecto.ConstraintError, ~r/unique/, fn -> Repo.insert!(second) end

      for state <- ~w(replaced withdrawn) do
        ended = %{second | id: UUIDv7.generate(), current_state: state}
        assert %Normal{} = Repo.insert!(ended)
        Repo.delete!(ended)
      end

      # Nor a number that is taken.
      again = %{second | revision: 1, current_state: "withdrawn"}
      assert_raise Ecto.ConstraintError, ~r/unique/, fn -> Repo.insert!(again) end
    end
  end

  describe "an entry" do
    test "has the document in two parts, and names the owner and the agent apart" do
      id = UUIDv7.generate()
      {:ok, normal} = set(key(), 0, limits(), %{execution_id: id})
      entry = Repo.one!(Entry)
      assert {entry.kind, entry.target, entry.namespace} == {"normal", host_id(), "web"}
      assert {entry.gateway, entry.principal} == {"macus", "owner:me"}

      metadata = Journal.metadata(entry)
      assert metadata["principal"] == "agent:build"
      assert metadata["execution_id"] == id

      assert Enum.sort(Map.keys(metadata)) ==
               ~w(event execution_id format gateway instance namespace_total normal_id operation principal revision)

      for name <- ~w(target namespace project projects), do: refute(is_map_key(metadata, name))
      assert {normal.owner_gateway, normal.owner_principal} == {"macus", "owner:me"}
      replayed()
    end

    test "that ends a normal has no limits, and can be from ExOS itself" do
      for {key, by} <- [{key(), owner()}, {other(), :system}] do
        {:ok, _} = set(key, 0)
        {:ok, _} = withdraw(key, 1, %{by: by})
        entry = Repo.get!(Entry, tip())
        assert {entry.target, entry.namespace} == {host_id(), key["namespace"]}

        assert Journal.metadata(entry) == %{
                 "event" => "withdrawn",
                 "gateway" => "macus",
                 "principal" => "agent:build",
                 "operation" => "incus_instance_create",
                 "revision" => 1
               }
      end

      assert %{principal: "system:exos", gateway: nil} = Repo.get!(Entry, tip())
      replayed()
    end

    test "that sets or ends a normal is never from its agent, and none that sets one from ExOS" do
      agent = %{gateway: "macus", principal: "agent:build"}
      # Another gateway can name the same agent.
      agents = [agent, %{agent | gateway: "other"}]

      for by <- [:system | agents],
          do: assert(unchanged(fn -> set(key(), 0, limits(), %{by: by}) end) == @refused)

      {:ok, _} = set(key(), 0)

      for by <- agents,
          do: assert(unchanged(fn -> withdraw(key(), 1, %{by: by}) end) == @refused)
    end
  end

  describe "the document" do
    @example %{
      "format" => "exos-normal/1",
      "gateway" => "macus",
      "principal" => "agent:build",
      "target" => "tgt_7c1f9e",
      "operation" => "incus_instance_create",
      "namespace" => "web",
      "revision" => 1
    }

    test "comes back whole from the row and from the entry, with one digest over all of it" do
      for {target, namespace} <- [{"tgt_7c1f9e", "web"}, {"tgt_7c1f9e", "api"}, {"tgt_2", "web"}] do
        key = key(%{"target" => target, "namespace" => namespace})
        {:ok, normal} = set(key, 0)

        whole =
          @example
          |> Map.merge(limits())
          |> Map.merge(%{"target" => target, "namespace" => namespace})

        hash = :crypto.hash(:sha256, ["exos-normal/1", 0, CanonicalJSON.encode!(whole)])
        assert normal.digest == "sha256:" <> Base.encode16(hash, case: :lower)
        assert Normals.document(normal) == whole
        assert Document.from_entry(Repo.get!(Entry, tip())) == {:ok, whole}
      end

      before = rows()
      assert before |> Enum.uniq_by(& &1.digest) |> length() == 3
      replayed()
      assert Enum.map(rows(), &Normals.document/1) == Enum.map(before, &Normals.document/1)
    end

    @lists ~w(instance_types profiles networks config_keys device_types)
    @amounts for(name <- ~w(cpu memory_bytes disk_bytes), do: ["instance", "limits", name]) ++
               for(
                 name <- ~w(instances cpu memory_bytes disk_bytes),
                 do: ["namespace_total", name]
               )

    defp instance(name, value), do: put_in(limits(), ["instance", name], value)
    defp without(path), do: limits() |> pop_in(path) |> elem(1)

    defp wrong_lists do
      names = for n <- 1..65, do: "name#{n}"
      wrong = [["/"], ["/etc"], ["/dev/kvm"], names, ["name", "name"]]
      wrong = wrong ++ [nil, "name", %{}, [nil], [1], ["*"]]
      for list <- @lists, value <- wrong, do: instance(list, value)
    end

    defp wrong_images do
      image = %{"remote" => "local", "fingerprint" => @digest}
      many = for n <- 1..65, do: %{image | "remote" => "r#{n}"}

      wrong = [
        %{"remote" => "local"},
        %{image | "fingerprint" => "short"},
        %{image | "remote" => "/srv"},
        Map.put(image, "alias", "debian"),
        @digest
      ]

      for images <- [many, [image, image], nil | Enum.map(wrong, &[&1])],
          do: instance("images", images)
    end

    defp wrong_amounts do
      for path <- @amounts,
          value <- [0, -1, 1.5, "1", nil, 9_007_199_254_740_992],
          do: put_in(limits(), path, value)
    end

    defp incomplete do
      parts = for name <- ["images", "limits" | @lists], do: ["instance", name]
      paths = [["instance"], ["namespace_total"]] ++ parts ++ @amounts
      [%{} | Enum.map(paths, &without/1)]
    end

    defp unknown do
      [
        instance("host_paths", []),
        instance("host_paths", ["/etc"]),
        put_in(limits(), ["instance", "limits", "swap"], 1),
        put_in(limits(), ["namespace_total", "running"], 1),
        Map.put(limits(), "project", "web"),
        Map.put(limits(), "note", "text"),
        Map.put(limits(), "principal", "agent:build"),
        Map.put(limits(), "revision", 1)
      ]
    end

    test "that lists a path of the host, too much, or anything unknown is refused" do
      for limits <-
            wrong_lists() ++ wrong_images() ++ wrong_amounts() ++ incomplete() ++ unknown() do
        assert unchanged(fn -> set(key(), 0, limits) end) == {:error, :invalid_normal},
               inspect(limits)
      end
    end

    test "that names an agent or a place in another form is refused" do
      for {field, value} <- [
            {"gateway", "a b"},
            {"principal", "agent build"},
            {"target", ""},
            {"namespace", "a/b"},
            {"operation", "Create"}
          ],
          do: assert(set(key(%{field => value}), 0) == {:error, :invalid_normal})

      assert rows() == [] and entries() == []
    end

    test "has at most 64 items in a list and 16 KiB in all" do
      names = &for n <- 1..64, do: String.pad_trailing("n#{n}_", &1, "x")
      full = put_in(limits(), ["instance", "config_keys"], names.(20))
      assert {:ok, normal} = set(key(), 0, full)
      size = &(&1 |> CanonicalJSON.encode!() |> byte_size())
      whole = Normals.document(normal)

      # One key as long as there is room, and then one byte more.
      room = 16_384 - size.(%{whole | "revision" => 2})
      long = names.(20 + div(room, 64))
      rest = rem(room, 64)
      long = List.update_at(long, 0, &(&1 <> String.duplicate("x", rest)))
      largest = put_in(limits(), ["instance", "config_keys"], long)
      assert {:ok, normal} = set(key(), 1, largest)
      assert size.(Normals.document(normal)) == 16_384

      over = update_in(largest, ["instance", "config_keys", Access.at(0)], &(&1 <> "x"))
      assert unchanged(fn -> set(key(), 2, over) end) == {:error, :invalid_normal}
      replayed()
    end

    test "that lists a setting known to be restricted is refused" do
      restricted = [{:config_key, "security.privileged"}, {:device_type, "unix-char"}]
      set = &Writer.run(fn -> Normals.set(key(), &1, restricted, change(0)) end)

      for {list, name} <- [{"config_keys", "security.privileged"}, {"device_types", "unix-char"}] do
        limits = update_in(limits(), ["instance", list], &[name | &1])
        assert unchanged(fn -> set.(limits) end) == {:error, :invalid_normal}
      end

      # The name counts only for its own list.
      assert {:ok, _} = set.(put_in(limits(), ["instance", "profiles"], ["security.privileged"]))
    end
  end

  describe "replay" do
    # Appends what no code of ExOS would write.
    defp forge(change) do
      {:ok, normal} = set(key(), 0)
      metadata = Journal.metadata(Repo.get!(Entry, tip()))

      metadata =
        Map.merge(metadata, %{"revision" => 2, "normal_id" => UUIDv7.generate()})

      attrs = Map.merge(owner(), %{kind: "normal", target: host_id(), namespace: "web"})
      {:ok, _} = attrs |> Map.put(:metadata, metadata) |> change.() |> Journal.append()
      normal
    end

    test "accepts what the forged entries below change" do
      forge(& &1)
      assert {:ok, 2} = Replay.rebuild()
      assert states() == [{1, "replaced", 2}, {2, "active", 1}]
    end

    withdrawal = %{
      "event" => "withdrawn",
      "gateway" => "macus",
      "principal" => "agent:build",
      "operation" => "incus_instance_create",
      "revision" => 1
    }

    metadata = fn change -> {:metadata, change} end

    for {name, change} <- [
          {"a revision that skips one", metadata.(%{"revision" => 3})},
          {"a revision that was there", metadata.(%{"revision" => 1})},
          {"another event", metadata.(%{"event" => "changed"})},
          {"no event", metadata.(%{"event" => nil})},
          {"another format", metadata.(%{"format" => "exos-normal/2"})},
          {"no ID", metadata.(%{"normal_id" => nil})},
          {"a target in the metadata", metadata.(%{"target" => "tgt_7c1f9e"})},
          {"a project in the metadata", metadata.(%{"project" => "web"})},
          {"no limits", metadata.(%{"instance" => nil})},
          {"the agent as its owner", {:principal, "agent:build"}},
          {"ExOS as its owner", {:principal, "system:exos"}},
          {"no gateway of its owner", {:gateway, nil}},
          {"another key without an earlier revision", {:namespace, "api"}},
          {"a withdrawal of another revision", {:whole, %{withdrawal | "revision" => 2}}},
          {"a withdrawal with limits", {:whole, Map.put(withdrawal, "instance", %{})}},
          {"a withdrawal without an active one",
           {:whole, %{withdrawal | "operation" => "other_create"}}}
        ] do
      test "refuses #{name}, and keeps the rows" do
        normal = forge(&forged(&1, unquote(Macro.escape(change))))
        assert unchanged(&Replay.verify/0) == @refused
        assert unchanged(&Replay.rebuild/0) == @refused
        assert rows() == [normal]
      end
    end

    # Each of them after an entry that is good.
    for {name, by, good} <- [
          {"a withdrawal by an owner without a gateway", %{principal: "owner:me"}, 1},
          {"a second withdrawal", %{gateway: "macus", principal: "owner:me"}, 2}
        ] do
      test "refuses #{name}" do
        {:ok, _} = set(key(), 0)
        withdrawal = unquote(Macro.escape(withdrawal))
        attrs = %{kind: "normal", target: host_id(), namespace: "web", metadata: withdrawal}
        attrs = Map.merge(attrs, unquote(Macro.escape(by)))
        for _ <- 2..unquote(good)//1, do: {:ok, _} = Journal.append(attrs)
        assert Replay.rebuild() == {:ok, unquote(good)}
        {:ok, _} = Journal.append(attrs)
        assert Replay.rebuild() == @refused
      end
    end

    test "is not needed to notice an entry that was changed" do
      {:ok, normal} = set(key(), 0)
      Repo.query!("DROP TRIGGER journal_entries_no_update")
      # Nothing that the row has.
      Repo.update_all(Entry, set: [recorded_at: 1])
      assert_raise RuntimeError, fn -> Normals.active(key()) end
      assert unchanged(fn -> set(key(), 1) end) == @refused
      assert rows() == [normal]
    end

    defp forged(attrs, {:metadata, change}), do: update_in(attrs.metadata, &Map.merge(&1, change))
    defp forged(attrs, {:whole, metadata}), do: %{attrs | metadata: metadata}
    defp forged(attrs, {field, value}), do: %{attrs | field => value}

    test "notices a row that differs from the journal, is missing or was added" do
      {:ok, _} = set(key(), 0)
      {:ok, normal} = set(key(), 1)
      query = from n in Normal, where: n.id == ^normal.id

      for {field, value} <- [
            gateway: "other",
            principal: "agent:other",
            target: "other",
            namespace: "other",
            operation: "other",
            revision: 7,
            instance: %{},
            namespace_total: %{},
            digest: "sha256:" <> @digest,
            owner_gateway: "other",
            owner_principal: "owner:other",
            set_sequence: 9,
            ended_sequence: 9,
            current_state: "withdrawn",
            lock_version: 9
          ] do
        Repo.update_all(query, set: [{field, value}])
        assert Replay.verify() == @refused, "#{field}"
        assert_raise RuntimeError, fn -> Normals.active(key()) end
        Repo.update_all(query, set: [{field, Map.fetch!(normal, field)}])
        assert {:ok, 2} = Replay.verify()
      end

      Repo.delete_all(query)
      assert Replay.verify() == @refused
      Repo.insert!(normal)
      added = %{normal | id: UUIDv7.generate(), namespace: "api", set_sequence: 3}
      Repo.insert!(added)
      assert Replay.verify() == @refused
      assert {:ok, 2} = Replay.rebuild()
      assert length(rows()) == 2
    end
  end

  describe "after old entries were removed" do
    setup do
      {gateway_public, gateway_key} = keypair()
      :ok = Keys.put(seed(gateway_public))
      on_exit(fn -> Keys.put({:error, :no_seed}) end)
      :ok = Journal.sync_reader_key()
      {:ok, host: keypair(), gateway: gateway_key}
    end

    # `api` and `new` as they were left, and three revisions of `web`.
    defp history do
      {:ok, _} = set(key(), 0, limits(1))
      {:ok, _} = set(key(), 1, limits(2))
      {:ok, _} = set(other(), 0)
      {:ok, _} = withdraw(other(), 1)
      {:ok, web} = set(key(), 2, limits(3))
      web
    end

    defp normal_markers,
      do: Repo.all(from m in Marker, where: m.kind == "normal", order_by: m.sequence)

    test "the snapshot keeps the active revisions and the last numbers", ctx do
      web = history()
      %{manifest: manifest} = cut!(host_id(), ctx.host, ctx.gateway, tip())
      assert Repo.all(from e in Entry, where: e.kind == "normal") == []

      # Only the last entry of each.
      assert [ended, active] = normal_markers()
      assert Jason.decode!(ended.document)["metadata"]["event"] == "withdrawn"
      assert Jason.decode!(active.document)["metadata"]["revision"] == 3
      assert active.sequence == web.set_sequence and web.set_sequence <= manifest["sequence"]

      assert rows() == [web]
      assert Normals.active(key()) == web
      replayed()

      # Everything goes on from there.
      assert unchanged(fn -> set(other(), 1) end) == {:error, :normal_changed}
      assert {:ok, %{revision: 2}} = set(other(), 0)
      assert {:ok, %{revision: 4}} = set(key(), 3)
      assert [%{current_state: "replaced", digest: digest} | _] = rows()
      assert digest == web.digest
      replayed()
    end

    test "a second cut continues from the first", ctx do
      history()
      %{manifest: first} = cut!(host_id(), ctx.host, ctx.gateway, tip())
      {:ok, _} = withdraw(key(), 3)
      {:ok, api} = set(other(), 0)
      {_, key} = ctx.host
      {:ok, saved} = Checkpoint.issue(host_id(), key)
      {:ok, second} = Cut.propose(host_id(), key, tip())
      {public, _} = ctx.host
      acknowledgement = ExOS.JournalFixtures.acknowledge(second, ctx.gateway)

      # A gateway gets the same digest from the entries since then.
      assert :ok = Checkpoint.verify_cut(host_id(), public, saved, first, second, documents())
      assert {:ok, _} = Cut.prune(host_id(), public, second, acknowledgement)
      assert length(normal_markers()) == 4
      assert rows() == [api]
      assert Normals.active(key()) == nil
      replayed()
      assert {:ok, %{revision: 4}} = set(key(), 0)
      replayed()
    end

    test "a revision that ended behind the cut stays with its end", ctx do
      {:ok, _} = set(key(), 0)
      through = tip()
      {:ok, _} = set(key(), 1)
      cut!(host_id(), ctx.host, ctx.gateway, through)
      assert states() == [{1, "replaced", 2}, {2, "active", 1}]
      replayed()
    end

    test "a changed marker is noticed", ctx do
      history()
      cut!(host_id(), ctx.host, ctx.gateway, tip())
      Repo.query!("DROP TRIGGER journal_markers_no_update")
      %{id: id, document: document} = List.last(normal_markers())
      changed = String.replace(document, ~s("instances":4), ~s("instances":9))
      assert changed != document
      Repo.update_all(from(m in Marker, where: m.id == ^id), set: [document: changed])
      assert Replay.verify() == {:error, :snapshot_mismatch}
      assert Replay.rebuild() == {:error, :snapshot_mismatch}
      assert_raise RuntimeError, fn -> Normals.active(key()) end
    end

    # Its marker alone would not show that it is wrong.
    test "an entry that does not follow from those before it is never removed", ctx do
      {public, key} = ctx.host
      {:ok, normal} = set(key(), 0)
      # A cut of the good entry, which is acknowledged but not made yet.
      {:ok, manifest} = Cut.propose(host_id(), key, tip())
      acknowledgement = ExOS.JournalFixtures.acknowledge(manifest, ctx.gateway)

      withdrawal = key() |> Map.take(~w(gateway principal operation)) |> Map.put("revision", 2)
      withdrawal = Map.put(withdrawal, "event", "withdrawn")
      attrs = %{kind: "normal", target: host_id(), namespace: "web", metadata: withdrawal}
      {:ok, _} = Journal.append(Map.merge(attrs, owner()))
      assert Replay.verify() == @refused

      assert unchanged(fn -> Cut.propose(host_id(), key, tip()) end) == @refused
      prune = fn -> Cut.prune(host_id(), public, manifest, acknowledgement) end
      assert unchanged(prune) == @refused
      assert Replay.rebuild() == @refused
      assert normal_markers() == [] and rows() == [normal]
    end

    test "a normal that came with a decision leaves with its execution", ctx do
      now = System.os_time(:millisecond)
      id = execution("dispatch", now, [:intent, "failed"])
      ended = tip()
      {:ok, normal} = set(key(), 0, limits(), %{execution_id: id})
      ExOS.JournalFixtures.drop_contents()
      {_, key} = ctx.host
      # Not without the entry that names the execution too.
      assert {:ok, %{"sequence" => before}} = Cut.propose(host_id(), key, ended)
      assert before < Repo.get!(Execution, id).intent_sequence
      cut!(host_id(), ctx.host, ctx.gateway, tip())
      assert Repo.get(Execution, id) == nil
      assert Normals.active(key()) == normal
      replayed()
    end
  end

  test "each change writes its entry and the rows, and nothing else" do
    before = counts()
    refute Enum.any?(before, fn {table, _} -> table =~ ~r/event|transition/ end)
    changes = [fn -> set(key(), 0) end, fn -> set(key(), 1) end, fn -> withdraw(key(), 2) end]

    for {change, rows} <- Enum.zip(changes, [1, 2, 2]) do
      {:ok, _} = change.()
      changed = %{"journal_entries" => tip(), "approved_normals" => rows}
      assert counts() == Map.merge(before, changed)
    end
  end

  defp counts do
    for [table] <- Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows,
        into: %{},
        do: {table, Repo.query!("SELECT count(*) FROM \"#{table}\"").rows |> hd() |> hd()}
  end

  test "a read finds the entries of a key by their index" do
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(__MODULE__, event, &__MODULE__.report/4, self())
    Normals.active(key())
    :telemetry.detach(__MODULE__)
    assert_received {:read, sql, parameters}
    %{rows: plan} = Repo.query!("EXPLAIN QUERY PLAN " <> sql, parameters)
    assert Enum.any?(plan, &(List.last(&1) =~ "journal_normals"))
  end

  def report(_, _, %{source: "journal_entries"} = read, test),
    do: send(test, {:read, read.query, read.params})

  def report(_, _, _, _), do: :ok

  test "the column is the namespace" do
    columns = Repo.query!("SELECT name FROM pragma_table_info('approved_normals')").rows
    assert ["namespace"] in columns
    refute ["project"] in columns
    {:ok, _} = set(key(), 0)
    %{rows: rows, columns: names} = Repo.query!("SELECT * FROM approved_normals")
    row = Map.new(Enum.zip(names, hd(rows)))
    # Nor is it a second time in the limits.
    for field <- ~w(instance namespace_total),
        name <- ~w(target namespace project),
        do: refute(is_map_key(Jason.decode!(row[field]), name))
  end
end
