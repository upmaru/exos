defmodule ExOS.Policy.StoreTest do
  use ExOS.DataCase

  import ExOS.PolicyFixtures
  import ExUnit.CaptureLog

  alias ExOS.{CanonicalJSON, Journal, Policy, PolicyContinuity}
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal.{Entry, Writer}
  alias ExOS.Policy.{Authority, Installation, Revision, Settings, Store}
  alias Teals.MLDSA65

  @now 1_800_000_000_000
  @minute 60_000

  setup do
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @now)
    {public, private} = keypair()
    Process.put(:clock, clock)
    Process.put(:authority, private)
    {:ok, public: public}
  end

  # Helpers. A restart keeps the database and loses everything in memory.

  defp advance(ms), do: :atomics.add(Process.get(:clock), 1, ms)

  defp start(options) do
    clock = Process.get(:clock)
    options = Keyword.put(options, :clock, fn -> :atomics.get(clock, 1) end)
    start_supervised!({Store, options})
  end

  defp restart(options) do
    stop_supervised!(Store)
    start(options)
  end

  defp enrolled(public, overrides \\ []) do
    Keyword.merge(
      [
        mode: :enrolled,
        issuer: "opsmaru",
        target: target(),
        generation: 3,
        keys: %{"k1" => public}
      ],
      overrides
    )
  end

  defp baseline, do: [mode: :baseline, issuer: "macus", target: target()]
  defp standalone, do: [mode: :standalone, issuer: "operator", target: target()]

  defp evidence(_) do
    evidence = start_supervised!(PolicyContinuity)
    {:ok, evidence: evidence, continuity: {PolicyContinuity, evidence}}
  end

  defp json(kind, overrides), do: kind |> fields(overrides) |> Jason.encode!()

  defp sign(bytes, private \\ Process.get(:authority), key_id \\ "k1") do
    {:ok, signature} = MLDSA65.sign(private, Authority.policy_message(bytes))
    %{key_id: key_id, signature: signature}
  end

  defp activate_central(overrides \\ %{}) do
    bytes = json("central", Map.merge(%{"expires_at" => @now + 60 * @minute}, overrides))
    Store.activate(bytes, sign(bytes))
  end

  defp revoke(revision), do: activate_central(%{"revision" => revision, "grants" => []})

  # What the authority answers: its current revision, bound to the challenge.
  defp answer(overrides \\ %{}, private \\ Process.get(:authority)) do
    {:ok, challenge} = Store.challenge()
    %{revision: revision, digest: digest} = newest()

    payload =
      challenge
      |> Map.merge(%{
        "revision" => revision,
        "digest" => digest,
        "issued_at" => :atomics.get(Process.get(:clock), 1)
      })
      |> Map.merge(overrides)
      |> CanonicalJSON.encode!()

    {:ok, signature} = MLDSA65.sign(private, Authority.confirmation_message(payload))
    {payload, %{key_id: "k1", signature: signature}}
  end

  defp confirm(overrides \\ %{}) do
    {payload, signature} = answer(overrides)
    Store.confirm(payload, signature)
  end

  defp newest, do: Repo.one(from r in Revision, order_by: [desc: r.revision], limit: 1)
  defp installation, do: Repo.one!(from i in Installation, where: is_nil(i.ended_at))

  defp decide(plan \\ plan()) do
    {:ok, policy} = Store.current()
    Policy.evaluate(policy, plan, nil, :atomics.get(Process.get(:clock), 1))
  end

  # A disk snapshot holds both tables, the clock mark included.
  defp snapshot do
    for table <- ~w(policy_installations policy_revisions) do
      %{columns: columns, rows: rows} = Repo.query!("SELECT * FROM #{table}")
      {table, columns, rows}
    end
  end

  defp restore(tables) do
    for {table, _, _} <- Enum.reverse(tables), do: Repo.query!("DELETE FROM #{table}")

    for {table, columns, rows} <- tables, row <- rows do
      marks = Enum.map_join(columns, ", ", fn _ -> "?" end)
      Repo.query!("INSERT INTO #{table} (#{Enum.join(columns, ", ")}) VALUES (#{marks})", row)
    end
  end

  defp tick do
    send(Store, :tick)
    :sys.get_state(Store)
  end

  # The database can still be read. `columns` limits what it refuses to change.
  defp refuse_updates(columns \\ "") do
    Repo.query!("""
    CREATE TRIGGER refuse BEFORE UPDATE #{columns} ON policy_installations
    BEGIN SELECT RAISE(ABORT, 'disk full'); END
    """)
  end

  defp accept_updates, do: Repo.query!("DROP TRIGGER refuse")

  defp enroll(public, options \\ []) do
    options = enrolled(public, options)
    start(options)
    assert {:ok, :activated} = activate_central()
    assert :ok = confirm()
    options
  end

  describe "verified activation" do
    test "a confirmed central policy is in force with its identity", %{public: public} do
      enroll(public)
      assert {:ok, policy} = Store.current()
      assert policy.mode == :enrolled and policy.generation == 3
      assert policy.installation == installation().id

      assert Policy.identity(policy) ==
               %{issuer: "opsmaru", revision: 1, digest: newest().digest}

      assert {:allow, _} = decide()
    end

    test "a refused replacement keeps the active policy", %{public: public} do
      enroll(public)
      {:ok, before} = Store.current()
      {_, stranger} = keypair()
      good = json("central", %{"revision" => 2})
      altered = String.replace(good, "container", "virtual-machine")
      assert altered != good

      for {bytes, signature, reason} <- [
            {good, nil, :policy_untrusted},
            {good, sign(good, stranger), :policy_untrusted},
            {good, sign(good, Process.get(:authority), "k2"), :policy_untrusted},
            {altered, sign(good), :policy_untrusted},
            {"{", sign("{"), :policy_malformed},
            {json("standalone", %{}), nil, :policy_wrong_mode},
            {json("owner_grants", %{}), nil, :policy_wrong_mode}
          ] do
        assert {:error, ^reason} = Store.activate(bytes, signature)
      end

      # These carry the authority's own valid signature.
      for {change, reason} <- [
            {%{"issuer" => "other"}, :policy_wrong_issuer},
            {%{"target" => "exos-vz-2"}, :policy_wrong_target},
            {%{"generation" => 2}, :policy_wrong_generation},
            {%{"generation" => 4}, :policy_wrong_generation},
            {%{"format" => "exos-policy/2"}, :policy_format_unsupported},
            {%{"expires_at" => @now}, :policy_not_valid},
            {%{"not_before" => @now + 1}, :policy_not_valid},
            {%{"comment" => "no"}, :policy_malformed}
          ] do
        assert {:error, ^reason} = activate_central(Map.put(change, "revision", 2))
      end

      assert {:ok, ^before} = Store.current()
      assert Repo.aggregate(Revision, :count) == 1
    end

    test "a confirmation cannot pass as a policy signature", %{public: public} do
      start(enrolled(public))
      bytes = json("central", %{})

      {:ok, signature} =
        MLDSA65.sign(Process.get(:authority), Authority.confirmation_message(bytes))

      assert {:error, :policy_untrusted} =
               Store.activate(bytes, %{key_id: "k1", signature: signature})
    end

    test "one revision has one meaning", %{public: public} do
      enroll(public)
      assert {:ok, :activated} = activate_central(%{"revision" => 5})
      {:ok, active} = Store.current()

      # Reinstalling is idempotent, whatever the layout of the same content.
      assert {:ok, :unchanged} = activate_central(%{"revision" => 5})

      pretty =
        "central"
        |> fields(%{"revision" => 5, "expires_at" => @now + 60 * @minute})
        |> Jason.encode!(pretty: true)

      assert {:ok, :unchanged} = Store.activate(pretty, sign(pretty))
      assert {:ok, ^active} = Store.current()

      assert {:error, :policy_revision_conflict} =
               activate_central(%{"revision" => 5, "grants" => []})

      for revision <- [1, 4],
          do: assert({:error, :policy_older} = activate_central(%{"revision" => revision}))

      assert {:ok, ^active} = Store.current()
      assert Repo.aggregate(Revision, :count) == 2
    end

    test "a revocation after discovery denies the next decision", %{public: public} do
      enroll(public)
      assert {:allow, _} = decide()
      assert {:ok, :activated} = revoke(2)
      assert {:deny, %{reason: :operation_not_granted}} = decide()
      assert {:error, :policy_older} = activate_central()
      assert {:deny, _} = decide()
    end

    test "concurrent documents for one revision activate exactly one", %{public: public} do
      enroll(public)

      documents =
        for n <- 1..8 do
          bytes =
            json("central", %{
              "revision" => 2,
              "grants" => [grant(%{"namespaces" => ["p#{n}"]})]
            })

          {bytes, sign(bytes)}
        end

      results =
        documents
        |> Task.async_stream(fn {bytes, signature} -> Store.activate(bytes, signature) end)
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == {:ok, :activated})) == 1
      assert Enum.count(results, &(&1 == {:error, :policy_revision_conflict})) == 7
    end

    test "a failed write leaves the active policy alone", %{public: public} do
      enroll(public)
      {:ok, before} = Store.current()

      Repo.query!("""
      CREATE TRIGGER fail_revision BEFORE INSERT ON policy_revisions
      BEGIN SELECT RAISE(ABORT, 'disk full'); END
      """)

      assert {:error, :policy_unavailable} = revoke(2)
      Repo.query!("DROP TRIGGER fail_revision")
      assert {:ok, ^before} = Store.current()
      assert {:ok, :activated} = revoke(2)
    end

    test "a verified document is parsed and verified once per start", %{public: public} do
      options = enroll(public)
      cached = fn -> :ets.match(Store, {{:document, :"$1"}, :_}) end
      assert cached.() == [[newest().id]]
      assert {:ok, :activated} = revoke(2)
      assert cached.() == [[newest().id]]

      # A read uses the verified copy, and a restart verifies the stored bytes again.
      Repo.query!("UPDATE policy_revisions SET document = '{}'")
      assert {:ok, policy} = Store.current()
      assert Policy.identity(policy).revision == 2
      restart(options)
      assert cached.() == []
      assert {:error, :policy_untrusted} = Store.current()
    end

    test "an admission inside the writer sees every committed activation", %{public: public} do
      enroll(public)
      assert {:ok, :activated} = revoke(2)

      # The store is blocked, so an answer cannot come from its process.
      :sys.suspend(Store)
      assert {:ok, {:ok, policy}} = Writer.run(fn -> {:ok, Store.current()} end)
      :sys.resume(Store)
      assert Policy.identity(policy).revision == 2
    end
  end

  describe "restart" do
    test "without continuity evidence an enrolled host has to refresh online",
         %{public: public} do
      options = enroll(public)
      restart(options)
      assert {:error, :policy_unconfirmed} = Store.current()

      # Delivering a stored or newer document again is not proof that it is current.
      assert {:ok, :unchanged} = activate_central()
      assert {:error, :policy_unconfirmed} = Store.current()
      assert {:ok, :activated} = activate_central(%{"revision" => 2})
      assert {:error, :policy_unconfirmed} = Store.current()

      assert :ok = confirm()
      assert {:allow, _} = decide()
    end

    test "a confirmation proves only the exact current revision, once", %{public: public} do
      options = enroll(public)
      {_, stranger} = keypair()
      captured = answer()
      assert :ok = Store.confirm(elem(captured, 0), elem(captured, 1))
      restart(options)

      assert {:error, :confirmation_mismatch} =
               Store.confirm(elem(captured, 0), elem(captured, 1))

      {payload, signature} = answer(%{}, stranger)
      assert {:error, :policy_untrusted} = Store.confirm(payload, signature)

      {payload, _} = answer()
      assert {:error, :policy_untrusted} = Store.confirm(payload, sign(payload))

      for {change, reason} <- [
            {%{"nonce" => "other"}, :confirmation_mismatch},
            {%{"issuer" => "other"}, :confirmation_mismatch},
            {%{"target" => "exos-vz-2"}, :confirmation_mismatch},
            {%{"generation" => 2}, :confirmation_mismatch},
            {%{"installation" => "other"}, :confirmation_mismatch},
            {%{"revision" => 2}, :policy_superseded},
            {%{"digest" => "sha256:other"}, :policy_superseded},
            {%{"extra" => 1}, :confirmation_malformed},
            {%{"revision" => "1"}, :confirmation_malformed}
          ] do
        assert {:error, ^reason} = confirm(change)
        assert {:error, :policy_unconfirmed} = Store.current()
      end

      # An answer is spent once, and only the latest challenge counts.
      {payload, signature} = answer()
      {:ok, _} = Store.challenge()
      assert {:error, :confirmation_mismatch} = Store.confirm(payload, signature)
      assert {:error, :policy_unconfirmed} = Store.current()
      {payload, signature} = answer()
      assert :ok = Store.confirm(payload, signature)
      assert {:error, :confirmation_mismatch} = Store.confirm(payload, signature)
      assert {:ok, _} = Store.current()
    end

    test "an authority that names a newer revision stops the older one", %{public: public} do
      enroll(public)
      assert {:error, :policy_superseded} = confirm(%{"revision" => 2})
      assert {:error, :policy_unconfirmed} = Store.current()
      assert {:ok, :activated} = revoke(2)
      assert :ok = confirm()
      assert {:deny, _} = decide()
    end

    test "stored policy that was altered is not used", %{public: public} do
      enroll(public)

      for change <- [
            "document = replace(document, 'container', 'virtual-machine')",
            "document = replace(document, '1800003600000', '1900003600000')",
            "signature = NULL, key_id = NULL",
            "revision = 7"
          ] do
        saved = snapshot()
        Repo.query!("UPDATE policy_revisions SET #{change}")
        restart(enrolled(public))
        assert {:error, :policy_untrusted} = Store.current()
        restore(saved)
      end

      # Removing the authority's key ends its policy too.
      {other, _} = keypair()
      restart(enrolled(other))
      assert {:error, :policy_untrusted} = Store.current()
    end
  end

  describe "another configuration" do
    test "ends the installation with an entry of ExOS itself" do
      start(standalone())
      %{id: id} = installation()
      restart(standalone())
      assert Repo.aggregate(Entry, :count) == 0

      restart(Keyword.put(standalone(), :issuer, "other"))
      assert installation().id != id

      assert %{current_state: "ended", lock_version: 2, ended_at: @now} =
               Repo.get!(Installation, id)

      assert %{kind: "transition", principal: "system:exos"} = entry = Repo.one!(Entry)

      assert Journal.metadata(entry) == %{
               "record_type" => "policy_installations",
               "record_id" => id,
               "name" => "end",
               "from" => "active",
               "to" => "ended"
             }
    end

    test "cannot end it without that entry, and then no policy is in force" do
      start(standalone())
      before = installation()
      stop_supervised!(Store)

      Repo.query!("""
      CREATE TRIGGER full BEFORE INSERT ON journal_entries
      BEGIN SELECT RAISE(ABORT, 'no space'); END
      """)

      start(Keyword.put(standalone(), :issuer, "other"))
      assert {:error, :policy_unavailable} = Store.current()
      assert installation() == before
      assert Repo.aggregate(Installation, :count) == 1

      # It is not refused until the next restart: the next tick opens the policy.
      Repo.query!("DROP TRIGGER full")
      tick()
      assert {:error, :policy_incomplete} = Store.current()
      assert {:ok, :activated} = Store.activate(json("standalone", %{"issuer" => "other"}))
      assert {:ok, _} = Store.current()
    end

    test "a start that fails says what kind of error it was and is repeated" do
      for {kind, fail} <- [
            {"RuntimeError", fn -> raise "marked" end},
            {"an exit", fn -> exit(:marked) end}
          ] do
        broken = :atomics.new(1, [])
        :atomics.put(broken, 1, 1)

        # The writer reads the clock too, and answers for its own failures.
        clock = fn ->
          store? = self() == Process.whereis(Store)
          if store? and :atomics.get(broken, 1) == 1, do: fail.(), else: @now
        end

        options = [clock: clock] ++ standalone()
        log = capture_log(fn -> start_supervised!({Store, options}) end)
        assert log =~ "Policy start failed with #{kind}"
        refute log =~ "marked"
        assert {:error, :policy_unavailable} = Store.current()
        :atomics.put(broken, 1, 0)
        tick()
        assert {:error, :policy_incomplete} = Store.current()
        stop_supervised!(Store)
      end
    end
  end

  describe "the host of the seed" do
    setup %{public: public} do
      on_exit(fn -> Keys.put({:error, :no_seed}) end)
      {:ok, seed: seed(public)}
    end

    # A host whose ID is not the target that the grants name.
    defp host(seed, id), do: Keys.put(%{seed | host_id: id, targets: [target(), id]})

    defp local(options \\ standalone()), do: Keyword.delete(options, :target)
    defp for_host(id, overrides \\ %{}), do: json("standalone", Map.put(overrides, "target", id))

    test "is what a policy without a configured target is for", %{seed: seed} do
      host(seed, "mac-1")
      start(local())
      assert {:error, :policy_incomplete} = Store.current()
      assert {:error, :policy_wrong_target} = Store.activate(for_host(target()))
      assert {:ok, :activated} = Store.activate(for_host("mac-1"))
      assert {:ok, %{target: "mac-1"}} = Store.snapshot()
      # The grants name the target that agents use.
      assert {:allow, _} = decide()

      restart(local())
      assert {:allow, _} = decide()
      assert Repo.aggregate(Installation, :count) == 1
    end

    test "does not replace a configured target", %{seed: seed} do
      host(seed, "mac-1")
      start(standalone())
      assert {:ok, :activated} = Store.activate(for_host(target()))
      host(seed, "mac-2")
      assert {:allow, _} = decide()
      Keys.put({:error, :no_seed})
      assert {:allow, _} = decide()
      assert Repo.aggregate(Installation, :count) == 1
    end

    test "has to be known, and an enrollment names its target itself",
         %{seed: seed, public: public} do
      host(seed, "mac-1")
      options = Keyword.delete(enrolled(public), :target)
      assert {:error, :policy_settings_invalid} = Settings.parse(options)
      start(options)
      assert {:error, :policy_settings_invalid} = Store.current()
      assert Repo.aggregate(Installation, :count) == 0
    end

    test "unknown at start gives no policy until a seed is loaded", %{seed: seed} do
      for reason <- [:no_seed, :unreadable, :invalid] do
        Keys.put({:error, reason})
        log = capture_log(fn -> start(local()) end)
        assert log =~ "No deployment policy can be used (policy_host_unknown)"
        assert Store.configured?()
        assert {:error, :policy_host_unknown} = Store.current()
        assert {:error, :policy_host_unknown} = Store.snapshot()
        assert {:error, :policy_host_unknown} = Store.activate(for_host("mac-1"))
        assert Repo.aggregate(Installation, :count) == 0
        stop_supervised!(Store)
      end

      start(local())
      assert capture_log(fn -> tick() end) == ""
      host(seed, "mac-1")
      assert {:ok, :activated} = Store.activate(for_host("mac-1"))
      assert {:allow, _} = decide()
    end

    @tag :tmp_dir
    test "lost with a damaged seed stops the policy, and the repaired file brings it back",
         %{public: public, tmp_dir: dir} do
      file = Path.join(dir, "seed.json")
      gateways = [{"macus", [{"k1", public, %{}}]}]
      good = Jason.encode!(seed_document(gateways, %{"host_id" => "mac-1"}))
      reload = fn bytes -> File.write!(file, bytes) && Seed.load(file) end

      load = fn bytes ->
        case reload.(bytes) do
          {:ok, seed} -> Keys.put(seed)
          error -> Keys.put(error)
        end
      end

      load.(good)
      start(local())
      assert {:ok, :activated} = Store.activate(for_host("mac-1"))
      {:ok, before} = Store.current()
      held = installation()

      for damage <- ["", "{", Jason.encode!(%{Jason.decode!(good) | "host_id" => "two words"})] do
        log =
          capture_log(fn ->
            load.(damage)
            :sys.get_state(Store)
            assert {:error, :policy_host_unknown} = Store.current()
            assert {:error, :policy_host_unknown} = Store.activate(for_host("mac-1"))
          end)

        assert log =~ "policy_host_unknown"
        assert installation().id == held.id
        load.(good)
        :sys.get_state(Store)
        assert Store.current() == {:ok, before}
      end
    end

    test "that changes ends the policy of the other host for good", %{seed: seed} do
      host(seed, "mac-1")
      start(local())
      five = for_host("mac-1", %{"revision" => 5})
      assert {:ok, :activated} = Store.activate(five)
      {:ok, old} = Store.current()

      host(seed, "mac-2")
      :sys.get_state(Store)
      assert {:error, :policy_incomplete} = Store.current()
      assert %{target: "mac-2"} = installation()
      assert %{current_state: "ended"} = Repo.get!(Installation, old.installation)

      transition = Repo.one!(from e in Entry, where: e.kind == "transition")
      assert %{"record_id" => id, "to" => "ended"} = Journal.metadata(transition)
      assert id == old.installation

      # The document of the other host cannot come along, and neither can its approvals.
      assert {:error, :policy_wrong_target} = Store.activate(five)
      strict = %{"grants" => [grant(%{"approval" => "always"})]}
      assert {:ok, :activated} = Store.activate(for_host("mac-2", strict))
      {:ok, new} = Store.current()
      approval = approval(%{installation: old.installation})
      assert {:approval_required, _} = Policy.evaluate(new, plan(), approval, @now)

      # The way back does not revive it either. Only the provisioner does.
      host(seed, "mac-1")
      :sys.get_state(Store)
      assert {:error, :policy_incomplete} = Store.current()
      assert {:error, :policy_older} = Store.activate(for_host("mac-1", %{"revision" => 4}))
      assert {:ok, :activated} = Store.activate(five)
      assert {:allow, _} = decide()
    end

    test "that changed while the host was off ends it at the next start", %{seed: seed} do
      host(seed, "mac-1")
      start(local())
      assert {:ok, :activated} = Store.activate(for_host("mac-1"))
      stop_supervised!(Store)
      host(seed, "mac-2")
      start(local())
      assert {:error, :policy_incomplete} = Store.current()
      assert %{target: "mac-2"} = installation()
    end

    test "counts from the moment the seed changes, before the store has noticed",
         %{seed: seed} do
      host(seed, "mac-1")
      start(local())
      assert {:ok, :activated} = Store.activate(for_host("mac-1"))

      :sys.suspend(Store)
      host(seed, "mac-2")
      assert {:error, :policy_unavailable} = Store.current()
      Keys.put({:error, :invalid})
      assert {:error, :policy_host_unknown} = Store.current()
      host(seed, "mac-1")
      assert {:allow, _} = decide()
      :sys.resume(Store)
      :sys.get_state(Store)
      assert {:allow, _} = decide()
      assert Repo.aggregate(Installation, :count) == 1
    end

    test "takes a change back if the seed becomes another one before the commit",
         %{seed: seed} do
      test = self()

      # Once the new revision is written, and before its transaction ends.
      during = fn fun ->
        handler = fn _, _, %{source: source, query: query}, _ ->
          if source == "policy_revisions" and query =~ "INSERT" do
            :telemetry.detach("during")
            fun.()
            send(test, :interrupted)
          end
        end

        :ok = :telemetry.attach("during", [:ex_os, :repo, :query], handler, nil)
        on_exit(fn -> :telemetry.detach("during") end)
      end

      host(seed, "mac-1")
      start(local(baseline()))
      own = fn id, revision -> json("owner_grants", %{"target" => id, "revision" => revision}) end
      base = fn revision -> json("baseline", %{"target" => "mac-1", "revision" => revision}) end
      assert {:ok, :activated} = Store.activate(base.(1))
      assert {:ok, :activated} = Store.activate_owner_grants(own.("mac-1", 1), "owner")
      {:ok, before} = Store.current()

      for change <- [
            fn -> Store.activate(base.(2)) end,
            fn -> Store.activate_owner_grants(own.("mac-1", 2), "owner") end
          ] do
        during.(fn -> Keys.put({:error, :invalid}) end)

        capture_log(fn ->
          assert {:error, :policy_host_unknown} = change.()
          assert_received :interrupted
          :sys.get_state(Store)
        end)

        # The repaired seed brings back the policy from before the change.
        host(seed, "mac-1")
        :sys.get_state(Store)
        assert Store.current() == {:ok, before}
        assert Repo.aggregate(Revision, :count) == 2
      end

      during.(fn -> host(seed, "mac-2") end)
      assert {:error, :policy_unavailable} = Store.activate(base.(2))
      assert_received :interrupted
      :sys.get_state(Store)
      assert Repo.aggregate(Revision, :count) == 2
      assert {:error, :policy_incomplete} = Store.current()
    end

    test "refuses a change for the host before, also before the store has noticed",
         %{seed: seed} do
      host(seed, "mac-1")
      start(local())
      assert {:ok, :activated} = Store.activate(for_host("mac-1"))

      :sys.replace_state(Store, fn state ->
        Phoenix.PubSub.unsubscribe(ExOS.PubSub, "gateway:keys")
        state
      end)

      host(seed, "mac-2")
      later = for_host("mac-1", %{"revision" => 2})
      assert {:error, :policy_wrong_target} = Store.activate(later)
      Keys.put({:error, :invalid})
      capture_log(fn -> assert {:error, :policy_host_unknown} = Store.activate(later) end)
      assert Repo.aggregate(Revision, :count) == 1
    end

    test "that changes during a read is no reason to call the policy unconfirmed",
         %{seed: seed} do
      host(seed, "mac-1")
      start(local())
      assert {:ok, :activated} = Store.activate(for_host("mac-1"))
      {:ok, before} = Store.current()
      test = self()

      # `fun` runs once, at the first query of `pid` for the installation.
      during = fn pid, fun ->
        handler = fn _, _, %{source: source}, _ ->
          if self() == pid and source == "policy_installations" do
            :telemetry.detach("during")
            send(test, {:seen, fun.()})
          end
        end

        :ok = :telemetry.attach("during", [:ex_os, :repo, :query], handler, nil)
        on_exit(fn -> :telemetry.detach("during") end)
      end

      # The store closes the policy while a caller reads it.
      during.(test, fn ->
        Keys.put({:error, :invalid})
        :sys.get_state(Store)
      end)

      capture_log(fn -> assert {:error, :policy_unavailable} = Store.current() end)
      assert_received {:seen, _}
      host(seed, "mac-1")
      :sys.get_state(Store)
      assert Store.current() == {:ok, before}

      # A caller reads while the store opens for another host, and the seed is back already.
      # The store asks for its installation in the journal writer.
      during.(Process.whereis(Writer), fn ->
        host(seed, "mac-1")
        Store.current()
      end)

      host(seed, "mac-2")
      :sys.get_state(Store)
      assert_received {:seen, {:error, :policy_unavailable}}
    end

    test "is followed by the tick if the news of a change was lost", %{seed: seed} do
      host(seed, "mac-1")
      start(local())
      assert {:ok, :activated} = Store.activate(for_host("mac-1"))

      :sys.replace_state(Store, fn state ->
        Phoenix.PubSub.unsubscribe(ExOS.PubSub, "gateway:keys")
        state
      end)

      host(seed, "mac-2")
      :sys.get_state(Store)
      assert {:error, :policy_unavailable} = Store.current()
      tick()
      assert {:error, :policy_incomplete} = Store.current()
    end
  end

  describe "with continuity evidence" do
    setup :evidence

    test "a read during a restart says that the policy cannot be read",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      test = self()

      # As on a host, where the configuration outlives the process.
      previous = Application.get_env(:exos, Store, [])
      on_exit(fn -> Application.put_env(:exos, Store, previous) end)
      Application.put_env(:exos, Store, options)

      # A second read in the same place would run this again.
      during = fn name, pid, fun ->
        handler = fn _, _, %{source: source}, _ ->
          if self() == pid.() and source == "policy_installations" and
               Process.put(name, true) == nil,
             do: fun.()
        end

        :ok = :telemetry.attach(name, [:ex_os, :repo, :query], handler, nil)
        on_exit(fn -> :telemetry.detach(name) end)
      end

      # The process restarts completely between two steps of one read.
      during.("restart", fn -> test end, fn -> restart(options) end)
      assert {:error, :policy_unavailable} = Store.current()
      assert {:ok, _} = Store.current()

      # A read at any step of the start. The policy is never merely unconfirmed.
      seen = fn _, _, _, _ ->
        if self() == Process.whereis(Store) and Process.put(:reading, true) == nil do
          send(test, {:seen, Store.current()})
          Process.delete(:reading)
        end
      end

      :ok = :telemetry.attach("start", [:ex_os, :repo, :query], seen, nil)
      on_exit(fn -> :telemetry.detach("start") end)
      restart(options)
      :telemetry.detach("start")
      assert {:ok, _} = Store.current()
      {:messages, messages} = Process.info(self(), :messages)
      results = for {:seen, result} <- messages, do: result
      assert {:error, :policy_unavailable} in results
      assert Enum.all?(results, &(&1 == {:error, :policy_unavailable} or match?({:ok, _}, &1)))
    end

    test "a disconnected restart keeps the policy until it expires",
         %{public: public, continuity: continuity, evidence: evidence} do
      options = enroll(public, continuity: continuity)
      installation = installation().id

      assert {:ok, %{revision: 1, generation: 3, installation: ^installation}} =
               PolicyContinuity.held(evidence)

      advance(59 * @minute)
      restart(options)
      assert {:allow, _} = decide()

      # It expires while the host is down.
      stop_supervised!(Store)
      advance(@minute)
      start(options)
      assert {:error, :policy_not_valid} = Store.current()

      # It also expires while the host is up, and a refresh cannot extend it.
      assert :ok = confirm()
      assert {:error, :policy_not_valid} = Store.current()

      assert {:ok, :activated} =
               activate_central(%{"revision" => 2, "expires_at" => @now + 120 * @minute})

      assert {:allow, _} = decide()
    end

    test "a snapshot from before a revocation cannot bring the grant back",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      before = snapshot()
      advance(@minute)
      assert {:ok, :activated} = revoke(2)

      # The clock still advances, so the restored mark looks fine.
      stop_supervised!(Store)
      restore(before)
      advance(@minute)
      start(options)
      assert newest().revision == 1
      assert {:error, :policy_unconfirmed} = Store.current()

      # Nor can delivering the old document again, or an authentic one in between.
      assert {:error, :policy_older} = activate_central()
      assert {:error, :policy_unconfirmed} = Store.current()
      assert {:error, :policy_revision_conflict} = activate_central(%{"revision" => 2})

      assert {:ok, :activated} = revoke(2)
      assert :ok = confirm()
      assert {:deny, _} = decide()
    end

    test "a newer revision named by the authority stops the older one across restarts",
         %{public: public, continuity: continuity, evidence: evidence} do
      options = enroll(public, continuity: continuity)
      before = snapshot()
      revoked = json("central", %{"revision" => 2, "grants" => []})
      {:ok, %{digest: digest}} = Policy.Document.parse(revoked)
      assert {:error, :policy_superseded} = confirm(%{"revision" => 2, "digest" => digest})
      assert {:ok, %{revision: 2, digest: ^digest}} = PolicyContinuity.held(evidence)
      restart(options)
      assert {:error, :policy_unconfirmed} = Store.current()

      # Restoring the disk does not help, because the evidence moved.
      stop_supervised!(Store)
      restore(before)
      start(options)
      assert {:error, :policy_unconfirmed} = Store.current()

      assert {:ok, :activated} = Store.activate(revoked, sign(revoked))
      assert :ok = confirm()
      assert {:deny, _} = decide()
    end

    test "a superseded policy stays stopped when the evidence cannot move",
         %{public: public, continuity: continuity, evidence: evidence} do
      options = enroll(public, continuity: continuity)
      PolicyContinuity.fail(evidence, :write)
      assert {:error, :continuity_unavailable} = confirm(%{"revision" => 2})
      PolicyContinuity.fail(evidence, nil)
      assert {:ok, %{revision: 1}} = PolicyContinuity.held(evidence)
      restart(options)
      assert {:error, :policy_unconfirmed} = Store.current()
    end

    test "an answer that names an older revision never lowers the evidence",
         %{public: public, continuity: continuity, evidence: evidence} do
      enroll(public, continuity: continuity)
      assert {:ok, :activated} = activate_central(%{"revision" => 3})
      assert {:error, :policy_superseded} = confirm(%{"revision" => 2})
      assert {:ok, %{revision: 3}} = PolicyContinuity.held(evidence)
    end

    test "evidence is raised before the policy, and a failure stops the old one",
         %{public: public, continuity: continuity, evidence: evidence} do
      options = enroll(public, continuity: continuity)

      for failure <- [:write, :read, :raise] do
        PolicyContinuity.fail(evidence, failure)
        assert {:error, :continuity_unavailable} = revoke(2)
        assert {:error, :policy_unconfirmed} = Store.current()
        assert newest().revision == 1
        PolicyContinuity.fail(evidence, nil)

        # The host has seen a newer policy, so only a refresh ends this.
        restart(options)
        assert {:error, :policy_unconfirmed} = Store.current()
        assert :ok = confirm()
        restart(options)
        assert {:ok, _} = Store.current()
      end

      # The evidence moved but the database write failed. The old policy cannot
      # resume after a restart.
      Repo.query!("""
      CREATE TRIGGER fail_revision BEFORE INSERT ON policy_revisions
      BEGIN SELECT RAISE(ABORT, 'disk full'); END
      """)

      assert {:error, :policy_unavailable} = revoke(2)
      Repo.query!("DROP TRIGGER fail_revision")
      assert {:ok, %{revision: 2}} = PolicyContinuity.held(evidence)
      restart(options)
      assert {:error, :policy_unconfirmed} = Store.current()
    end

    test "a refresh that cannot write or match the evidence stops a usable policy",
         %{public: public, continuity: continuity, evidence: evidence} do
      options = enroll(public, continuity: continuity)
      {:ok, held} = PolicyContinuity.held(evidence)

      for {found, failure, reason} <- [
            {:none, :write, :continuity_unavailable},
            {{:ok, held}, :read, :continuity_unavailable},
            {{:ok, %{held | revision: 2}}, nil, :policy_older},
            {{:ok, %{held | digest: "sha256:other"}}, nil, :policy_revision_conflict}
          ] do
        assert {:ok, _} = Store.current()
        PolicyContinuity.set(evidence, found)
        PolicyContinuity.fail(evidence, failure)
        assert {:error, ^reason} = confirm()
        assert {:error, :policy_unconfirmed} = Store.current()

        # Evidence that matches again does not replace the refresh.
        PolicyContinuity.fail(evidence, nil)
        PolicyContinuity.set(evidence, {:ok, held})
        restart(options)
        assert {:error, :policy_unconfirmed} = Store.current()
        assert :ok = confirm()
      end
    end

    test "an answer that cannot be saved or compared stops a usable policy",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)

      # The stop cannot be saved at first either. The tick saves it later.
      refuse_updates()
      assert {:error, :policy_unavailable} = confirm()
      assert {:error, :policy_unconfirmed} = Store.current()
      accept_updates()
      assert {:error, :policy_unconfirmed} = Store.current()
      tick()
      assert %{refresh_required: 1} = installation()
      restart(options)
      assert {:error, :policy_unconfirmed} = Store.current()
      assert :ok = confirm()
      assert {:ok, _} = Store.current()

      {payload, signature} = answer()
      Repo.query!("ALTER TABLE policy_revisions RENAME TO unreadable")
      assert {:error, :policy_unavailable} = Store.confirm(payload, signature)
      Repo.query!("ALTER TABLE unreadable RENAME TO policy_revisions")
      assert {:error, :policy_unconfirmed} = Store.current()
      assert %{refresh_required: 1} = installation()
      assert :ok = confirm()
      assert {:ok, _} = Store.current()
    end

    test "an answer to another challenge does not stop the policy",
         %{public: public, continuity: continuity} do
      enroll(public, continuity: continuity)
      assert {:error, :confirmation_mismatch} = confirm(%{"nonce" => "other", "revision" => 2})
      assert {:ok, _} = Store.current()
    end

    test "unreadable or missing evidence needs a refresh, which restores it",
         %{public: public, continuity: continuity, evidence: evidence} do
      options = enroll(public, continuity: continuity)

      PolicyContinuity.fail(evidence, :read)
      restart(options)
      assert {:error, :policy_unconfirmed} = Store.current()
      assert {:error, :continuity_unavailable} = confirm()
      PolicyContinuity.fail(evidence, nil)

      PolicyContinuity.set(evidence, :none)
      restart(options)
      assert {:error, :policy_unconfirmed} = Store.current()

      # An unconfirmed document must not create evidence for itself.
      assert {:ok, :activated} = activate_central(%{"revision" => 2})
      assert PolicyContinuity.held(evidence) == :none
      restart(options)
      assert {:error, :policy_unconfirmed} = Store.current()

      assert :ok = confirm()
      assert {:ok, %{revision: 2}} = PolicyContinuity.held(evidence)
      restart(options)
      assert {:ok, _} = Store.current()
    end

    test "lost storage needs a new enrollment generation",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      assert {:ok, :activated} = activate_central(%{"revision" => 9})
      stop_supervised!(Store)
      Repo.delete_all(Revision)
      Repo.delete_all(Installation)

      for _ <- 1..2 do
        start(options)
        assert {:error, :enrollment_lost} = Store.current()
        assert {:error, :enrollment_lost} = activate_central(%{"revision" => 10})
        assert {:error, :enrollment_lost} = Store.challenge()
        stop_supervised!(Store)
      end

      # A new generation starts its own revisions and refuses the old ones.
      start(Keyword.put(options, :generation, 4))
      assert {:error, :policy_wrong_generation} = activate_central(%{"revision" => 10})
      assert {:ok, :activated} = activate_central(%{"generation" => 4})
      assert :ok = confirm()
      assert {:allow, _} = decide()

      # The previous generation cannot return.
      restart(options)
      assert {:error, :enrollment_ended} = Store.current()
    end

    test "evidence of a newer enrollment stops an older one on lost storage",
         %{public: public, continuity: continuity, evidence: evidence} do
      options = enroll(public, continuity: continuity, generation: 3)
      {:ok, held} = PolicyContinuity.held(evidence)
      newer = {:ok, %{held | generation: 4}}
      PolicyContinuity.set(evidence, newer)
      stop_supervised!(Store)
      Repo.delete_all(Revision)
      Repo.delete_all(Installation)

      start(options)
      assert {:error, :enrollment_lost} = Store.current()
      assert {:error, :enrollment_lost} = activate_central()
      assert PolicyContinuity.held(evidence) == newer
    end
  end

  describe "clock" do
    setup :evidence

    test "a clock behind the persisted mark stops the policy until a refresh",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      advance(10 * @minute)
      send(Store, :tick)
      :sys.get_state(Store)
      assert installation().clock_high_water == @now + 10 * @minute

      advance(-1)
      assert {:error, :clock_unreliable} = Store.current()
      :sys.get_state(Store)

      # Neither the right time, a restart nor another document clears it.
      advance(@minute)
      assert {:error, :clock_unreliable} = Store.current()
      restart(options)
      assert {:error, :clock_unreliable} = Store.current()
      assert {:ok, :activated} = activate_central(%{"revision" => 2})
      assert {:error, :clock_unreliable} = Store.current()

      assert :ok = confirm()
      assert {:allow, _} = decide()
    end

    test "a clock moved back while the host was down is noticed",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      stop_supervised!(Store)
      advance(-@minute)
      start(options)
      assert {:error, :clock_unreliable} = Store.current()

      # A refresh fails while the clock disagrees with the authority's.
      assert {:error, :clock_unreliable} = confirm(%{"issued_at" => @now + 10 * @minute})
      assert :ok = confirm()
      assert {:allow, _} = decide()
      assert installation().clock_high_water == @now - @minute
    end

    test "a mark that cannot be saved stops a policy with an expiry until a refresh",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      advance(@minute)
      refuse_updates("OF clock_high_water")
      tick()
      assert {:error, :clock_unreliable} = Store.current()
      assert %{clock_suspect: 1, clock_high_water: @now} = installation()
      accept_updates()

      # Neither a later save, a newer document nor a restart clears it.
      tick()
      assert {:error, :clock_unreliable} = Store.current()
      assert {:ok, :activated} = activate_central(%{"revision" => 2})
      assert {:error, :clock_unreliable} = Store.current()
      restart(options)
      assert {:error, :clock_unreliable} = Store.current()

      assert :ok = confirm()
      assert {:allow, _} = decide()
      tick()
      assert {:allow, _} = decide()
    end

    test "an activation that cannot save the mark stops the active policy",
         %{public: public} do
      enroll(public)

      for overrides <- [%{}, %{"revision" => 2}] do
        assert {:allow, _} = decide()
        advance(@minute)
        refuse_updates("OF clock_high_water")
        assert {:error, :policy_unavailable} = activate_central(overrides)
        accept_updates()
        assert newest().revision == 1
        assert {:error, :clock_unreliable} = Store.current()
        assert :ok = confirm()
      end
    end

    test "the stop survives a restart while the database refuses every write" do
      bytes = json("standalone", %{"expires_at" => @now + 60 * @minute})
      start(standalone())
      assert {:ok, :activated} = Store.activate(bytes)
      advance(@minute)
      refuse_updates()
      tick()
      assert {:error, :clock_unreliable} = Store.current()
      assert %{clock_suspect: 0} = installation()
      restart(standalone())
      assert {:error, :clock_unreliable} = Store.current()

      # In memory it does not depend on the database, and the next tick saves it.
      accept_updates()
      assert {:error, :clock_unreliable} = Store.current()
      tick()
      assert %{clock_suspect: 1} = installation()
      restart(standalone())
      assert {:error, :clock_unreliable} = Store.current()

      # A refresh that cannot be saved changes nothing.
      refuse_updates()
      assert {:error, :policy_unavailable} = Store.activate(bytes)
      assert {:error, :clock_unreliable} = Store.current()
      accept_updates()
      assert {:ok, :unchanged} = Store.activate(bytes)
      assert {:allow, _} = decide()
    end

    test "a policy without a validity window does not stop" do
      start(standalone())
      assert {:ok, :activated} = Store.activate(json("standalone", %{}))
      advance(@minute)
      tick()
      assert %{clock_high_water: @now, clock_suspect: 0} = installation()
      refuse_updates()
      tick()
      assert {:allow, _} = decide()
      restart(standalone())
      assert {:allow, _} = decide()
    end

    test "a stop ends with the last document that has a validity window" do
      start(baseline())
      assert {:ok, :activated} = Store.activate(json("baseline", %{}))
      timed = json("owner_grants", %{"expires_at" => @now + 10 * @minute})
      assert {:ok, :activated} = Store.activate_owner_grants(timed, "owner")
      refuse_updates("OF clock_high_water")
      tick()
      assert {:error, :clock_unreliable} = Store.current()
      accept_updates()

      lasting = json("owner_grants", %{"revision" => 2})
      assert {:ok, :activated} = Store.activate_owner_grants(lasting, "owner")
      assert {:allow, _} = decide()
      restart(baseline())
      assert {:allow, _} = decide()

      # The hold itself waits for a refresh.
      timed = json("owner_grants", %{"revision" => 3, "expires_at" => @now + 10 * @minute})
      assert {:ok, :activated} = Store.activate_owner_grants(timed, "owner")
      assert {:error, :clock_unreliable} = Store.current()
      assert {:ok, :unchanged} = Store.activate(json("baseline", %{}))
      assert {:allow, _} = decide()
    end

    test "documents that cannot be read count as having a validity window",
         %{public: public} do
      enroll(public)
      Repo.query!("ALTER TABLE policy_revisions RENAME TO unreadable")
      refuse_updates()
      tick()
      accept_updates()
      Repo.query!("ALTER TABLE unreadable RENAME TO policy_revisions")
      assert {:error, :clock_unreliable} = Store.current()
    end

    test "an answer whose time differs too much stops the policy until a refresh",
         %{public: public} do
      enroll(public)

      for difference <- [-300_001, 300_001] do
        assert {:ok, _} = Store.current()
        assert {:error, :clock_unreliable} = confirm(%{"issued_at" => @now + difference})
        assert {:error, :clock_unreliable} = Store.current()
        assert :ok = confirm(%{"issued_at" => @now + div(difference, 2)})
      end

      # The answer still says which revision is current.
      wrong = %{"issued_at" => @now + 300_001, "revision" => 2}
      assert {:error, :policy_superseded} = confirm(wrong)
      assert {:error, :policy_unconfirmed} = Store.current()
    end

    test "start and activation save the time, without clearing a hold",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      stop_supervised!(Store)
      advance(20 * @minute)
      start(options)
      assert installation().clock_high_water == @now + 20 * @minute

      advance(10 * @minute)
      assert {:ok, :activated} = activate_central(%{"revision" => 2})
      assert installation().clock_high_water == @now + 30 * @minute
      advance(-1)
      assert {:error, :clock_unreliable} = Store.current()
      :sys.get_state(Store)
      advance(@minute)
      assert {:ok, :activated} = activate_central(%{"revision" => 3})
      assert %{clock_suspect: 1} = installation()
      assert {:error, :clock_unreliable} = Store.current()
    end

    test "activation never lowers the mark or clears a required refresh",
         %{public: public} do
      enroll(public)
      advance(-1)
      assert {:ok, :activated} = activate_central(%{"revision" => 2})
      assert %{clock_high_water: @now, refresh_required: 0} = installation()
      assert {:error, :clock_unreliable} = Store.current()
      assert :ok = confirm()

      assert {:error, :policy_superseded} = confirm(%{"revision" => 3})
      advance(@minute)
      assert {:ok, :activated} = activate_central(%{"revision" => 3})
      assert %{refresh_required: 1, clock_high_water: mark} = installation()
      assert mark == @now + @minute - 1
      assert {:error, :policy_unconfirmed} = Store.current()
    end

    test "a clock that is corrected after start and before use is not suspect",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      stop_supervised!(Store)
      advance(-@minute)
      start(options)
      assert %{clock_suspect: 0} = installation()
      advance(2 * @minute)
      assert {:allow, _} = decide()
    end

    test "the tick notices a clock that is still behind after a start",
         %{public: public, continuity: continuity} do
      options = enroll(public, continuity: continuity)
      stop_supervised!(Store)
      advance(-@minute)
      start(options)
      tick()
      assert %{clock_suspect: 1, clock_high_water: @now} = installation()
    end

    test "the tick notices it without a caller", %{public: public} do
      enroll(public)
      advance(-1)
      send(Store, :tick)
      :sys.get_state(Store)
      assert installation().clock_suspect == 1
      advance(1)
      assert {:error, :clock_unreliable} = Store.current()
    end

    test "local policy with an expiry is refreshed by provisioning it again" do
      bytes = json("standalone", %{"expires_at" => @now + 10 * @minute})
      start(standalone())
      assert {:ok, :activated} = Store.activate(bytes)
      assert {:allow, _} = decide()
      advance(-1)
      assert {:error, :clock_unreliable} = Store.current()
      :sys.get_state(Store)
      assert {:ok, :unchanged} = Store.activate(bytes)
      assert {:allow, _} = decide()

      advance(10 * @minute + 1)
      assert {:error, :policy_not_valid} = Store.current()
    end
  end

  describe "modes" do
    test "without a configured mode there is no policy" do
      assert :ignore = Store.start_link([])
      assert {:error, :policy_unconfigured} = Store.current()
      assert {:error, :policy_unconfigured} = Store.activate(json("standalone", %{}))
    end

    test "invalid settings give no policy and keep core running", %{public: public} do
      for options <- [
            [mode: :other, issuer: "macus", target: "t"],
            Keyword.delete(standalone(), :issuer),
            Keyword.put(standalone(), :target, "two words"),
            Keyword.put(standalone(), :generation, 1),
            Keyword.put(standalone(), :unknown, 1),
            Keyword.put(standalone(), :continuity, {PolicyContinuity, nil}),
            enrolled(public, generation: 0),
            enrolled(public, keys: %{}),
            enrolled(public, keys: %{"k1" => "short"}),
            enrolled(public, continuity: {Enum, nil})
          ] do
        assert {:error, :policy_settings_invalid} = Settings.parse(options)
        start(options)
        assert {:error, :policy_settings_invalid} = Store.current()
        assert {:error, :policy_settings_invalid} = Store.activate("{}")
        stop_supervised!(Store)
      end
    end

    test "standalone policy survives a restart with no central connection" do
      start(standalone())
      assert {:error, :policy_incomplete} = Store.current()
      assert {:ok, :activated} = Store.activate(json("standalone", %{}))
      assert {:error, :policy_wrong_mode} = Store.challenge()
      restart(standalone())
      assert {:allow, _} = decide()
    end

    test "a mode change discards the policy, the enrollment and their approvals",
         %{public: public} do
      options = enroll(public)
      {:ok, old} = Store.current()

      restart(standalone())
      assert {:error, :policy_incomplete} = Store.current()
      assert {:error, :policy_wrong_mode} = activate_central(%{"revision" => 2})
      strict = %{"grants" => [grant(%{"approval" => "always"})]}
      assert {:ok, :activated} = Store.activate(json("standalone", strict))
      {:ok, new} = Store.current()

      approval = approval(%{installation: old.installation, generation: nil})
      assert {:approval_required, _} = Policy.evaluate(new, plan(), approval, @now)
      approval = %{approval | installation: new.installation}
      assert {:allow, _} = Policy.evaluate(new, plan(), approval, @now)

      # The old enrollment is over. Only a new generation can follow it.
      restart(options)
      assert {:error, :enrollment_ended} = Store.current()
      assert {:error, :enrollment_ended} = activate_central(%{"revision" => 2})
      restart(Keyword.put(options, :generation, 4))
      assert {:error, :policy_incomplete} = Store.current()
    end

    test "revision numbers stay used across a mode change" do
      start(standalone())
      five = json("standalone", %{"revision" => 5})
      assert {:ok, :activated} = Store.activate(five)
      restart(baseline())
      restart(standalone())
      assert {:error, :policy_incomplete} = Store.current()
      assert {:error, :policy_older} = Store.activate(json("standalone", %{"revision" => 4}))

      assert {:error, :policy_revision_conflict} =
               Store.activate(json("standalone", %{"revision" => 5, "grants" => []}))

      assert {:ok, :activated} = Store.activate(five)
      assert {:allow, _} = decide()
    end
  end

  describe "baseline mode" do
    setup do
      start(baseline())
      :ok
    end

    defp grants(overrides), do: %{"grants" => [grant(overrides)]}

    test "needs both documents and names both in its identity" do
      owner = json("owner_grants", %{})
      assert {:error, :policy_incomplete} = Store.activate_owner_grants(owner, "owner")
      assert {:ok, :activated} = Store.activate(json("baseline", %{}))
      assert {:error, :policy_incomplete} = Store.current()
      assert {:ok, :activated} = Store.activate_owner_grants(owner, "owner")
      assert {:ok, first} = Store.current()
      assert %{baseline_revision: 1, owner_grants_revision: 1} = Policy.identity(first)

      withdrawn = json("owner_grants", %{"revision" => 2, "grants" => []})
      assert {:ok, :activated} = Store.activate_owner_grants(withdrawn, "owner")
      assert {:ok, second} = Store.current()
      assert %{baseline_revision: 1, owner_grants_revision: 2} = Policy.identity(second)
      refute Policy.identity(first).digest == Policy.identity(second).digest
      assert {:deny, %{layer: :owner_grants}} = decide()
      assert {:error, :policy_older} = Store.activate_owner_grants(owner, "owner")
    end

    test "only a designated owner declares owner grants, under the owner's own name" do
      {:ok, :activated} = Store.activate(json("baseline", %{"owners" => ["owner", "second"]}))
      owner = json("owner_grants", %{})
      agent = json("owner_grants", %{"issuer" => "agent:claude"})

      assert {:error, :policy_not_owner} = Store.activate_owner_grants(owner, "agent:claude")
      assert {:error, :policy_wrong_issuer} = Store.activate_owner_grants(owner, "second")
      assert {:error, :policy_not_owner} = Store.activate_owner_grants(agent, "agent:claude")
      assert {:error, :policy_wrong_issuer} = Store.activate_owner_grants(agent, "owner")

      assert {:error, :policy_wrong_kind} =
               Store.activate_owner_grants(json("baseline", %{"revision" => 2}), "owner")

      assert {:error, :policy_wrong_target} =
               Store.activate_owner_grants(json("owner_grants", %{"target" => "other"}), "owner")

      # Owners share one revision sequence.
      assert {:ok, :activated} = Store.activate_owner_grants(owner, "owner")
      second = json("owner_grants", %{"issuer" => "second"})
      assert {:error, :policy_revision_conflict} = Store.activate_owner_grants(second, "second")
    end

    test "the provisioner's path does not accept owner grants, even under its own name" do
      {:ok, :activated} = Store.activate(json("baseline", %{}))
      own = json("owner_grants", %{"issuer" => "macus"})
      assert {:error, :policy_wrong_mode} = Store.activate(own)
      assert {:error, :policy_incomplete} = Store.current()
    end

    test "owner grants outside the baseline are refused whole, with their names" do
      {:ok, :activated} = Store.activate(json("baseline", %{}))
      {:ok, :activated} = Store.activate_owner_grants(json("owner_grants", %{}), "owner")
      {:ok, before} = Store.current()
      [approver] = fields("owner_grants")["approvers"]

      for {change, entry, fields} <- [
            {grants(%{"operations" => ["incus_instance_delete"]}), "grants/agents-create",
             [:operations]},
            {grants(%{"namespaces" => ["agents", "production"]}), "grants/agents-create",
             [:namespaces]},
            {grants(%{"config_keys" => ["security.privileged"], "host_paths" => ["/etc"]}),
             "grants/agents-create", [:config_keys, :host_paths]},
            {grants(%{"limits" => %{"cpu" => 5, "memory_bytes" => 1}}), "grants/agents-create",
             [:limits]},
            {grants(%{"limits" => %{"cpu" => 1}}), "grants/agents-create", [:limits]},
            {%{"approvers" => [%{approver | "principals" => ["friend"]}]}, "approvers/0",
             [:principals]},
            {%{
               "operator_readers" => [%{"principals" => ["friend"], "targets" => [target()]}]
             }, "operator_readers/0", [:principals]}
          ] do
        document = json("owner_grants", Map.put(change, "revision", 2))

        assert {:error, {:outside_baseline, [%{entry: ^entry, fields: ^fields}]}} =
                 Store.activate_owner_grants(document, "owner")
      end

      assert {:ok, ^before} = Store.current()
    end

    test "an owner cannot drop an approval the baseline always asks for" do
      {:ok, _} = Store.activate(json("baseline", grants(%{"approval" => "always"})))

      assert {:error, {:outside_baseline, [%{fields: [:approval]}]}} =
               Store.activate_owner_grants(json("owner_grants", %{}), "owner")
    end

    test "a narrower baseline applies at once and keeps the owner grants" do
      {:ok, _} = Store.activate(json("baseline", %{}))
      {:ok, _} = Store.activate_owner_grants(json("owner_grants", %{}), "owner")
      assert {:allow, _} = decide()
      narrow = Map.put(grants(%{"namespaces" => ["builds"]}), "revision", 2)
      assert {:ok, :activated} = Store.activate(json("baseline", narrow))
      assert {:deny, %{layer: :baseline}} = decide()
      {:ok, policy} = Store.current()
      assert %{baseline_revision: 2, owner_grants_revision: 1} = Policy.identity(policy)
    end
  end
end
