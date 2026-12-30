defmodule ExOS.Journal.NamespaceTest do
  use ExOS.DataCase

  import ExUnit.CaptureLog

  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.{Journal, UUIDv7}
  alias ExOS.Journal.{Checkpoint, Entry, Namespace, Projection, Replay, Writer}
  alias ExOS.JournalFixtures, as: Fixtures

  @fixture "test/fixtures/exos-journal-v1.json" |> File.read!() |> Jason.decode!()
  @unknown %{"namespace_unknown" => true}
  @digest String.duplicate("a", 64)

  defp attrs(more \\ %{}),
    do:
      Map.merge(%{kind: "refusal", target: host_id(), principal: "agent", gateway: "macus"}, more)

  # One of a namespace, one of none and one that does not know.
  defp three do
    for more <- [%{namespace: "web"}, %{}, %{metadata: @unknown}] do
      {:ok, entry} = Journal.append(attrs(more))
      entry
    end
  end

  describe "the field" do
    test "is in every document, also when it is empty, and in no metadata" do
      entries = three()
      assert Enum.map(entries, & &1.namespace) == ["web", nil, nil]
      documents = Enum.map(entries, &Journal.document/1)
      assert Enum.map(documents, &Map.fetch!(&1, "namespace")) == ["web", nil, nil]
      assert Enum.map(documents, & &1["metadata"]) == [%{}, %{}, @unknown]
      # The other fields stay as they were.
      refute Enum.any?(documents, &is_map_key(&1, "content_sha256"))
      assert Journal.verify_chain() == {:ok, 3}
    end

    test "cannot be changed in the database" do
      for %{sequence: sequence} <- three(), value <- ["other", nil] do
        assert_raise Exqlite.Error, ~r/append-only/, fn -> change(sequence, value) end
      end
    end

    test "breaks the chain at the entry where it was changed" do
      entries = three()
      Repo.query!("DROP TRIGGER journal_entries_no_update")

      for %{sequence: sequence, namespace: namespace} <- entries,
          value <- ["other", "", nil],
          value != namespace do
        change(sequence, value)
        assert Journal.verify_chain() == {:error, {:broken_at, sequence}}
        change(sequence, namespace)
        assert Journal.verify_chain() == {:ok, 3}
      end
    end

    defp change(sequence, value) do
      sql = "UPDATE journal_entries SET namespace = ? WHERE sequence = ?"
      Repo.query!(sql, [value, sequence])
    end
  end

  describe "a verifier outside ExOS" do
    setup do
      {public, key} = keypair()
      last = List.last(@fixture["entries"])
      fields = Map.take(last, ["sequence", "entry_hash"])
      tip = Map.put(fields, "host", host_id())
      checkpoint = Fixtures.sign(tip, key, "exos-journal-checkpoint/1")
      {:ok, advance: &Checkpoint.advance(host_id(), public, nil, checkpoint, &1)}
    end

    test "accepts the shared entries and none with another namespace", %{advance: advance} do
      entries = @fixture["entries"]
      assert Enum.map(entries, & &1["namespace"]) == ["web", nil, nil]
      assert Enum.map(entries, & &1["metadata"]["namespace_unknown"]) == [nil, nil, true]
      assert advance.(entries) == :ok

      for {entry, index} <- Enum.with_index(entries) do
        # What a verifier or a journal without the field would take for the entry.
        others = [Map.delete(entry, "namespace") | for(n <- ["other", nil], do: put(entry, n))]

        for other <- others, other != entry do
          assert advance.(List.replace_at(entries, index, other)) == {:error, :invalid_proof}
        end
      end
    end

    test "gets from ExOS what the shared entries have" do
      written =
        for entry <- @fixture["entries"] do
          fields = [:kind, :target, :namespace, :principal, :gateway, :metadata]
          attrs = Map.new(fields, &{&1, entry[to_string(&1)]})
          {:ok, row} = Journal.append(attrs, now: entry["recorded_at"])
          Map.put(Journal.document(row), "entry_hash", row.entry_hash)
        end

      assert written == @fixture["entries"]
    end

    defp put(entry, namespace), do: Map.put(entry, "namespace", namespace)
  end

  describe "an entry is refused with everything else in its write" do
    test "if its kind needs a namespace and it has none" do
      needed =
        for event <- ~w(namespace_opened namespace_closed namespace_access),
            do: %{kind: "policy", metadata: %{"event" => event}}

      policy = %{"policy_installation" => "one"}
      approved = %{"approval_id" => UUIDv7.generate(), "policy" => %{}}

      writes = [
        %{kind: "execution_recorded", metadata: %{"governed" => "write"}},
        %{kind: "approval_requested", metadata: policy},
        %{kind: "approval_decided", metadata: policy},
        %{kind: "capability_intent", metadata: approved}
      ]

      for more <- [%{kind: "normal"} | needed ++ writes] do
        assert refused(more) =~ "it has no namespace"
        # Not to know it does not help here.
        assert more |> Map.update(:metadata, @unknown, &Map.merge(&1, @unknown)) |> refused()

        assert {:ok, %{namespace: "web"}} =
                 Journal.append(attrs(Map.put(more, :namespace, "web")))
      end

      # The same kinds, but not of a governed write.
      others = [
        {"policy", %{"event" => "other"}},
        {"execution_recorded", %{}},
        {"approval_requested", %{}},
        {"approval_decided", %{}},
        {"capability_intent", %{"policy" => %{}}},
        {"capability_intent", Map.delete(approved, "policy")}
      ]

      for {kind, metadata} <- others,
          do: assert({:ok, _} = Journal.append(attrs(%{kind: kind, metadata: metadata})))
    end

    test "if it has a namespace and no target" do
      assert refused(%{namespace: "web", target: nil}) =~ "no target"
    end

    test "if the name is outside the pattern" do
      long = String.duplicate("a", 255)
      names = ["", "-", "-web", ".web", "a/b", "a:b", "a b", "web\n", "wéb", long <> "a", 1, :web]

      for name <- names do
        refute Namespace.name?(name)
        log = refused(%{namespace: name})
        assert log =~ "not a valid name"
        # Somebody else chose it, so it does not get into the log.
        if name in ["-web", "a/b", "wéb"], do: refute(log =~ name)
      end

      for name <- ["w", "_web", "9", "Web.a_b-c", "default", long] do
        assert {:ok, %{namespace: ^name}} = Journal.append(attrs(%{namespace: name}))
      end
    end

    test "if it says two things about its namespace" do
      assert refused(%{namespace: "web", metadata: @unknown}) =~ "unknown"

      for namespace <- ["web", nil] do
        more = %{namespace: namespace, metadata: %{"namespace" => "web"}}
        assert refused(more) =~ "its metadata has a namespace"
      end
    end

    test "also if the keys of its metadata are atoms, which are stored as strings" do
      opened = %{kind: "policy", metadata: %{event: "namespace_opened"}}
      assert refused(opened) =~ "it has no namespace"
      assert refused(%{metadata: %{namespace: "web"}}) =~ "its metadata has a namespace"
      assert refused(%{namespace: "web", metadata: %{namespace_unknown: true}}) =~ "unknown"
      assert {:ok, _} = Journal.append(attrs(Map.put(opened, :namespace, "web")))
    end

    # Returns the log. The first entry of the write is a good one.
    defp refused(more) do
      before = Repo.all(Entry)

      log =
        capture_log(fn ->
          write = fn ->
            now = System.os_time(:millisecond)
            {:ok, _} = Journal.append_in_transaction(attrs(), now)
            Journal.append_in_transaction(attrs(more), now)
          end

          assert Writer.run(write) == {:error, :journal_unavailable}
          assert Journal.append(attrs(more)) == {:error, :journal_unavailable}
        end)

      assert Repo.all(Entry) == before
      log
    end
  end

  test "one function gives an entry its namespace" do
    attrs = %{kind: "refusal", metadata: %{"code" => "x"}}
    assert Namespace.put(attrs, "web") == Map.put(attrs, :namespace, "web")
    assert Namespace.put(attrs, nil) == Map.put(attrs, :namespace, nil)
    unknown = %{kind: "refusal", namespace: nil, metadata: Map.put(@unknown, "code", "x")}
    assert Namespace.put(attrs, :unknown) == unknown
    assert Namespace.put(%{}, :unknown) == %{namespace: nil, metadata: @unknown}
  end

  describe "an execution" do
    # A governed write that waits, as its entries give it. Without a namespace it can only be
    # another execution, which asks for no approval.
    defp waiting(namespace) do
      id = UUIDv7.generate()
      now = System.os_time(:millisecond)
      operation = %{"operation_id" => "create", "contract_version" => "1"}
      step = Map.merge(operation, %{"execution_id" => id, "step_id" => "step"})
      route = %{"method" => "POST", "route" => "context:executions"}

      {:ok, admission} =
        Journal.append(
          attrs(%{
            kind: "routed_request",
            metadata: Map.put(route, "body", %{"sha256" => @digest})
          })
        )

      receipt = %{
        "admission_sequence" => admission.sequence,
        "dispatch_id" => id,
        "request_sha256" => @digest,
        "deadline" => now + 60_000
      }

      request = %{
        "approval_id" => id,
        "plan_sha256" => @digest,
        "issued_at" => now,
        "expires_at" => now + 60_000
      }

      entries =
        if namespace,
          do: [
            {"execution_recorded", Map.put(receipt, "governed", "write")},
            {"approval_requested", request}
          ],
          else: [{"execution_recorded", receipt}]

      for {kind, more} <- entries do
        entry = %{kind: kind, namespace: namespace, metadata: Map.merge(step, more)}
        {:ok, _} = Journal.append(attrs(entry))
      end

      {id, step}
    end

    test "has the namespace of its request, and replay restores it" do
      {web, _} = waiting("web")
      {none, _} = waiting(nil)

      for _ <- 1..2 do
        assert {:ok, 5} = Replay.rebuild()
        assert Repo.get!(Execution, web).namespace == "web"
        assert Repo.get!(Execution, none).namespace == nil
        Repo.delete_all(Execution)
      end

      assert {:ok, 5} = Replay.rebuild()

      for {id, value} <- [{web, "other"}, {web, nil}, {none, "web"}] do
        was = Repo.get!(Execution, id).namespace
        set(id, value)
        assert {:error, :journal_unavailable} = Replay.verify()
        set(id, was)
        assert {:ok, 5} = Replay.verify()
      end
    end

    defp set(id, namespace),
      do: Repo.update_all(from(x in Execution, where: x.id == ^id), set: [namespace: namespace])

    test "cannot be moved by an entry of another namespace or of none" do
      for {own, others} <- [{"web", ["other", nil]}, {nil, ["web"]}] do
        {id, step} = waiting(own)
        {:ok, _} = Replay.rebuild()
        before = {Repo.all(Entry), Repo.all(Execution)}

        for namespace <- others do
          assert move(id, step, namespace) == {:error, :journal_unavailable}
          assert {Repo.all(Entry), Repo.all(Execution)} == before
        end

        assert {:ok, {%{current_state: "not_submitted", namespace: ^own}, _}} =
                 move(id, step, own)
      end
    end

    defp move(id, step, namespace) do
      execution = Repo.get!(Execution, id)
      metadata = Map.put(step, "deadline", execution.deadline)
      entry = %{kind: "execution_not_submitted", namespace: namespace, metadata: metadata}

      Writer.run(fn ->
        now = System.os_time(:millisecond)
        append = fn -> Journal.append_in_transaction(attrs(entry), now) end
        Projection.move(execution, entry.kind, metadata, append)
      end)
    end

    test "cannot be rebuilt if a later entry of its approval has another namespace" do
      {id, _} = waiting("web")
      {:ok, _} = Replay.rebuild()
      request = Repo.get!(Approval, id)

      decision = %{
        "approval_id" => id,
        "decision" => "approve",
        "plan_sha256" => @digest,
        "request_sequence" => request.request_sequence
      }

      entry = %{kind: "approval_decided", principal: "owner", metadata: decision}
      {:ok, _} = Journal.append(attrs(entry))
      assert {:error, :journal_unavailable} = Replay.rebuild()
    end
  end

  test "the database calls the value namespace and nothing project" do
    %{rows: tables} = Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'")

    columns =
      for [table] <- tables, into: %{} do
        %{rows: rows} = Repo.query!("SELECT name FROM pragma_table_info(?)", [table])
        {table, List.flatten(rows)}
      end

    assert "namespace" in columns["journal_entries"]
    assert "namespace" in columns["executions"]
    assert "namespace" in columns["approved_normals"]

    for {table, names} <- columns,
        name <- ~w(project projects),
        do: refute(name in names, "#{table} has the column #{name}")
  end
end
