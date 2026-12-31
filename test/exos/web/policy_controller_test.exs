defmodule ExOS.Web.PolicyControllerTest do
  @moduledoc "Who can read the policy and replace the owner grants, over the signed gateway API."
  use ExOS.ConnCase

  import ExOS.PolicyFixtures, except: [document: 1, document: 2]
  import ExUnit.CaptureLog

  alias ExOS.{Admission, Dispatcher, GovernedFixture, Journal, Policy, Repo}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approvals, Audit, Governance, Registry}
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Checkpoint, Content, Entry, Signer, Writer}
  alias ExOS.Policy.{OwnerGrants, Revision, Store}
  alias Teals.MLDSA65

  @path "/policy/owner-grants"
  @owner ["policy.read", "policy.write"]
  @operator ["journal.read", "policy.read"]
  @minute 60_000

  setup do
    {public, key} = keypair()
    :ok = Keys.put(seed(public))
    clock = :atomics.new(2, signed: true)
    Process.put(:clock, clock)
    keys = [Approvals, Audit, Governance]
    previous = for k <- keys, do: {k, Application.fetch_env(:exos, k)}

    on_exit(fn ->
      Keys.put({:error, :no_seed})

      Enum.each(previous, fn
        {k, {:ok, value}} -> Application.put_env(:exos, k, value)
        {k, :error} -> Application.delete_env(:exos, k)
      end)
    end)

    {:ok, key: key, public: public}
  end

  # The store's clock runs `shift` ms away from the real one.
  defp shift(ms), do: :atomics.put(Process.get(:clock), 1, ms)

  # Every look at that clock takes `ms`, like a slow database would.
  defp stall(ms), do: :atomics.put(Process.get(:clock), 2, ms)

  # Runs `change` while a replacement by the owner waits for the journal writer.
  defp while_waiting(bytes, caller, change) do
    :sys.suspend(Writer)
    task = Task.async(fn -> OwnerGrants.replace(caller, bytes) end)
    await_write(Process.whereis(Writer))
    change.()
    :sys.resume(Writer)
    Task.await(task)
  end

  defp await_write(writer) do
    {:messages, messages} = Process.info(writer, :messages)

    unless Enum.any?(messages, &match?({:"$gen_call", _, {:run, _, _, _, _}}, &1)) do
      Process.sleep(5)
      await_write(writer)
    end
  end

  defp start(options) do
    clock = Process.get(:clock)

    now = fn ->
      Process.sleep(:atomics.get(clock, 2))
      now() + :atomics.get(clock, 1)
    end

    start_supervised!({Store, Keyword.merge([target: target(), clock: now], options)})
  end

  defp baseline(overrides \\ %{}) do
    start(mode: :baseline, issuer: "macus")
    {:ok, :activated} = Store.activate(json("baseline", overrides))
    {:ok, :activated} = Store.activate_owner_grants(json("owner_grants"), "owner")
    :ok
  end

  defp json(kind, overrides \\ %{}), do: kind |> fields(overrides) |> Jason.encode!()

  defp grants(revision, overrides \\ %{}),
    do: json("owner_grants", Map.put(overrides, "revision", revision))

  defp admitted(key, name, scopes, method, path, bytes, overrides) do
    headers = if method == "PUT", do: [{"content-type", "application/json"}], else: []
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    signed =
      %{
        "host" => "macus.internal",
        "audience" => Process.get(:host, host_id()),
        "method" => method,
        "path" => path,
        "principal" => name,
        "api_version" => "1",
        "scopes" => Enum.sort(scopes),
        "headers_sha256" => Headers.sha256(headers),
        "body" => %{"length" => byte_size(bytes), "sha256" => digest}
      }
      |> Map.merge(overrides)
      |> claims()
      |> signed_request(key, headers)

    {:ok, admitted} = Admission.admit(signed)

    conn =
      build_conn()
      |> Map.put(:host, "macus.internal")
      |> put_req_header("exos-assertion", signed.assertion)
      |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
      |> put_req_header("content-length", to_string(byte_size(bytes)))

    Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
  end

  defp put_grants(key, bytes, name \\ "owner", scopes \\ @owner, overrides \\ %{}),
    do: put(admitted(key, name, scopes, "PUT", @path, bytes, overrides), @path, bytes)

  defp read(key, name \\ "owner", scopes \\ @owner, overrides \\ %{}),
    do: get(admitted(key, name, scopes, "GET", "/policy", "", overrides), "/policy")

  defp report(key), do: json_response(read(key), 200)

  defp refused(conn, status, code) do
    assert %{"error" => %{"code" => ^code} = error} = json_response(conn, status)
    assert error["retryable"] == (status == 503)
    assert %{"code" => ^code} = List.last(entries("refusal"))
    error
  end

  defp entries(kind) do
    import Ecto.Query
    query = from e in Entry, where: e.kind == ^kind, order_by: e.sequence
    query |> Repo.all() |> Enum.map(&Journal.metadata/1)
  end

  defp active do
    {:ok, policy} = Store.current()
    Policy.identity(policy)
  end

  describe "a designated owner" do
    test "narrows a grant, and later decisions follow the new revision", %{key: key} do
      baseline()
      {:ok, before} = Store.current()
      assert {:allow, _} = Policy.evaluate(before, plan(), nil, now())

      # The document is the signed body itself, whitespace included.
      bytes = " " <> grants(2, %{"grants" => []}) <> "\n"
      conn = put_grants(key, bytes)

      assert %{"result" => "activated", "revision" => 2, "digest" => digest} =
               json_response(conn, 200)

      assert get_resp_header(conn, "cache-control") == ["no-store"]
      {:ok, policy} = Store.current()
      assert {:deny, %{layer: :owner_grants}} = Policy.evaluate(policy, plan(), nil, now())
      assert Repo.get_by!(Revision, kind: :owner_grants, revision: 2).document == bytes

      # One entry has the change, who made it and the sealed document.
      entry = Repo.one!(changes())
      assert %{principal: "owner", gateway: "macus", target: "exos-vz-1"} = entry
      metadata = Journal.metadata(entry)

      assert %{
               "event" => "owner_grants",
               "digest" => ^digest,
               "admission_sequence" => sequence,
               "policy" => %{"baseline_revision" => 1, "owner_grants_revision" => 2} = identity
             } = metadata

      assert identity["digest"] == active().digest
      assert %{"path" => @path, "method" => "PUT"} = Journal.metadata(Repo.get!(Entry, sequence))
      assert open_content(entry) == bytes
      access = Repo.get!(Entry, entry.sequence + 1)

      assert {access.principal, access.gateway, access.target, access.namespace} ==
               {"owner", "macus", target(), "agents"}

      assert Journal.metadata(access) == %{
               "event" => "namespace_access",
               "activation_sequence" => entry.sequence,
               "added" => [],
               "removed" => ["agent:claude"],
               "added_more" => 0,
               "removed_more" => 0
             }

      assert is_nil(access.content_sha256)
      refute entry.metadata =~ "incus_instance_create"
      assert {:ok, _} = Journal.verify_chain()
    end

    test "leaves no document in the log, even at debug level", %{key: key} do
      baseline()
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)
      log = capture_log(fn -> assert json_response(put_grants(key, grants(2)), 200) end)
      assert log =~ "INSERT INTO \"journal_entries\""
      refute log =~ "agents-create"
    end

    test "sees after a lost reply whether the revision is active, and can repeat it", %{key: key} do
      baseline()
      bytes = grants(2, %{"grants" => []})
      _lost = put_grants(key, bytes)

      assert %{"status" => "active", "owner_grants" => %{"revision" => 2, "digest" => digest}} =
               report(key)

      assert {:ok, %{digest: ^digest}} = Policy.Document.parse(bytes)
      identity = active()

      assert %{"result" => "unchanged", "revision" => 2, "digest" => ^digest} =
               json_response(put_grants(key, bytes), 200)

      assert active() == identity
      assert [%{"policy" => %{"owner_grants_revision" => 2}}] = owner_changes()
    end

    test "cannot reuse a revision or go back", %{key: key} do
      baseline()
      assert json_response(put_grants(key, grants(3)), 200)
      identity = active()
      refused(put_grants(key, grants(3, %{"grants" => []})), 409, "policy_revision_conflict")
      refused(put_grants(key, grants(2)), 409, "policy_older")
      assert active() == identity
    end

    test "gets a document beyond the baseline refused whole, with its entries", %{key: key} do
      baseline()
      identity = active()
      allowed = grant(%{"id" => "allowed"})
      delete = grant(%{"id" => "delete", "operations" => ["incus_instance_delete"]})
      newcomer = grant(%{"id" => "newcomer", "principals" => ["agent:newcomer"]})
      [approver] = fields("owner_grants")["approvers"]

      bytes =
        grants(2, %{
          "grants" => [allowed, delete, newcomer],
          "approvers" => [%{approver | "principals" => ["agent:newcomer"]}],
          "operator_readers" => [
            %{"principals" => ["agent:newcomer"], "targets" => [target()]}
          ]
        })

      log =
        capture_log(fn ->
          error = refused(put_grants(key, bytes), 422, "policy_outside_baseline")

          assert error["entries"] == [
                   %{"entry" => "grants/delete", "fields" => ["operations"]},
                   %{"entry" => "grants/newcomer", "fields" => ["principals"]},
                   %{"entry" => "approvers/0", "fields" => ["principals"]},
                   %{"entry" => "operator_readers/0", "fields" => ["principals"]}
                 ]

          refute inspect(error) =~ "agent:newcomer"
        end)

      refute log =~ "newcomer"
      assert active() == identity
      assert owner_changes() == []

      # The journal has the document only as sealed content.
      for entry <- Repo.all(Entry), do: refute(entry.metadata =~ "newcomer")
    end

    test "gets a typed reason for a document that does not fit", %{key: key} do
      baseline()
      identity = active()

      for {bytes, status, code} <- [
            {json("baseline", %{"revision" => 2}), 422, "policy_wrong_kind"},
            {grants(2, %{"issuer" => "macus"}), 422, "policy_wrong_issuer"},
            {grants(2, %{"target" => "exos-vz-2"}), 422, "policy_wrong_target"},
            {grants(2, %{"expires_at" => 1}), 422, "policy_not_valid"},
            {grants(2, %{"format" => "exos-policy/9"}), 400, "policy_format_unsupported"},
            {grants(2, %{"extra" => true}), 400, "policy_malformed"},
            {grants(2, %{"grants" => [grant(%{"projects" => ["agents"]})]}), 400,
             "policy_malformed"},
            {grants("2"), 400, "policy_malformed"},
            {"[]", 400, "policy_malformed"},
            {String.duplicate(" ", 262_144) <> grants(2), 400, "policy_malformed"}
          ],
          do: refused(put_grants(key, bytes), status, code)

      # The usual receiver refuses JSON that has two meanings.
      twice = String.replace(grants(2), "{", ~s({"revision":1,), global: false)
      assert_error_sent(400, fn -> put_grants(key, twice) end)
      assert %{"code" => "invalid_body"} = List.last(entries("refusal"))
      assert active() == identity
    end

    test "cannot have another body activated than the signed one", %{key: key} do
      baseline()
      identity = active()
      signed = grants(2, %{"grants" => []})
      other = String.replace(signed, ~s("revision":2), ~s("revision":3))
      assert byte_size(other) == byte_size(signed)
      conn = admitted(key, "owner", @owner, "PUT", @path, signed, %{})

      assert %{"error" => %{"code" => "body_integrity"}} =
               json_response(put(conn, @path, other), 403)

      assert active() == identity
    end

    test "needs the signed scope, a supported version and time", %{key: key} do
      baseline()
      identity = active()
      bytes = grants(2)

      error = refused(put_grants(key, bytes, "owner", ["policy.read"]), 403, "scope_missing")
      assert error["scope"] == "policy.write"
      error = refused(read(key, "owner", ["policy.write"]), 403, "scope_missing")
      assert error["scope"] == "policy.read"

      for overrides <- [%{"generation" => 3}, %{"api_version" => "2"}] do
        code = "unsupported_execution_api"
        refused(put_grants(key, bytes, "owner", @owner, overrides), 400, code)
        refused(read(key, "owner", @owner, overrides), 400, code)
      end

      # Admission tolerates 30 seconds of skew. A context does not act late.
      late = %{"issued_at" => now() - 10_000, "deadline" => now() - 1}
      refused(put_grants(key, bytes, "owner", @owner, late), 401, "assertion_expired")
      refused(read(key, "owner", @owner, late), 401, "assertion_expired")
      # Not even another refusal, which would tell something about the policy.
      refused(put_grants(key, bytes, "macus", @owner, late), 401, "assertion_expired")
      assert active() == identity
    end
  end

  describe "an owner whose baseline has a prefix for new principals" do
    defp opened do
      baseline(%{"grants" => [grant(), open_grant(%{"id" => "new-agents"})]})
      active()
    end

    defp named(revision, name, overrides \\ %{}) do
      new = grant(Map.merge(%{"id" => "new", "principals" => [name]}, overrides))
      grants(revision, %{"grants" => [grant(), new]})
    end

    test "names an agent that the host has never seen, without a new baseline", %{key: key} do
      before = opened()
      new = plan(%{principal: "agent:new"})
      {:ok, policy} = Store.current()
      # The baseline covers it, and the owner has not named it.
      assert {:deny, %{layer: :owner_grants}} = Policy.evaluate(policy, new, nil, now())

      assert json_response(put_grants(key, named(2, "agent:new")), 200)
      assert %{baseline_revision: 1, owner_grants_revision: 2} = active()
      assert active().digest != before.digest
      {:ok, policy} = Store.current()
      assert {:allow, _} = Policy.evaluate(policy, new, nil, now())

      assert {:deny, _} = Policy.evaluate(policy, %{new | principal: "agent:other"}, nil, now())
      assert {:deny, _} = Policy.evaluate(policy, %{new | gateway: "opsmaru"}, nil, now())
      assert report(key)["owner_grants"]["not_permitted"] == []
    end

    test "cannot give them more than that one baseline grant", %{key: key} do
      wide = grant(%{"namespaces" => ["agents", "builds"]})
      baseline(%{"grants" => [open_grant(%{"id" => "new-agents", "approval" => "always"}), wide]})
      identity = active()
      always = %{"approval" => "always"}

      for {more, field} <- [
            {%{"namespaces" => ["production"]}, "namespaces"},
            # Another grant has this project, but only for the agent it lists.
            {%{"namespaces" => ["builds"]}, "namespaces"},
            {%{"operations" => ["incus_instance_delete"]}, "operations"},
            {%{"limits" => %{"cpu" => 5, "memory_bytes" => 1}}, "limits"},
            {%{"approval" => "restricted"}, "approval"},
            {%{"principals" => ["agent:new", "person:new"]}, "principals"}
          ] do
        bytes = named(2, "agent:new", Map.merge(always, more))
        error = refused(put_grants(key, bytes), 422, "policy_outside_baseline")
        assert error["entries"] == [%{"entry" => "grants/new", "fields" => [field]}]
      end

      assert active() == identity
      assert json_response(put_grants(key, named(2, "agent:new", always)), 200)
    end

    test "cannot name a prefix or a wildcard", %{key: key} do
      identity = opened()
      error = refused(put_grants(key, named(2, "agent:")), 422, "policy_outside_baseline")
      assert error["entries"] == [%{"entry" => "grants/new", "fields" => ["principals"]}]
      refused(put_grants(key, named(2, "agent:*")), 400, "policy_malformed")
      refused(put_grants(key, grants(2, %{"grants" => [open_grant()]})), 400, "policy_malformed")
      assert active() == identity
    end

    test "cannot make them approvers or operator readers", %{key: key} do
      identity = opened()
      [approver] = fields("owner_grants")["approvers"]
      reader = %{"principals" => ["agent:new"], "targets" => [target()]}

      for {field, entry} <- [
            {"approvers", %{approver | "principals" => ["agent:new"]}},
            {"operator_readers", reader}
          ] do
        error =
          refused(put_grants(key, grants(2, %{field => [entry]})), 422, "policy_outside_baseline")

        assert error["entries"] == [%{"entry" => field <> "/0", "fields" => ["principals"]}]
      end

      assert active() == identity
    end

    test "sees them lose access with a later baseline without the prefix", %{key: key} do
      opened()
      assert json_response(put_grants(key, named(2, "agent:new")), 200)
      {:ok, :activated} = Store.activate(json("baseline", %{"revision" => 2}))
      {:ok, policy} = Store.current()

      assert {:deny, %{reason: :operation_not_granted, layer: :baseline}} =
               Policy.evaluate(policy, plan(%{principal: "agent:new"}), nil, now())

      assert {:allow, _} = Policy.evaluate(policy, plan(), nil, now())

      assert report(key)["owner_grants"]["not_permitted"] == [
               %{"entry" => "grants/new", "fields" => ["principals"]}
             ]
    end
  end

  describe "anyone else" do
    test "is refused without learning about the policy or the document", %{key: key} do
      baseline()
      identity = active()

      for name <- ["agent:claude", "agent:pi", "macus", "owner:other"] do
        documents = [
          grants(2),
          grants(2, %{"issuer" => name}),
          grants(1),
          grants(2, %{"extra" => true}),
          grants(2, %{"grants" => [grant(%{"namespaces" => ["production"]})]})
        ]

        for bytes <- documents do
          error = refused(put_grants(key, bytes, name), 403, "policy_forbidden")
          assert Map.keys(error) == ["code", "message", "retryable"]
        end

        refused(read(key, name), 403, "policy_forbidden")
        refused(read(key, name, ["policy.read", "journal.read"]), 403, "policy_forbidden")
      end

      assert active() == identity
      assert owner_changes() == []
    end

    test "loses the owner's rights with the baseline that gave them", %{key: key} do
      baseline(%{"owners" => ["owner", "second"]})
      assert json_response(put_grants(key, grants(2, %{"issuer" => "second"}), "second"), 200)
      {:ok, :activated} = Store.activate(json("baseline", %{"revision" => 2}))
      late = grants(3, %{"issuer" => "second"})
      refused(put_grants(key, late, "second"), 403, "policy_forbidden")
      refused(read(key, "second"), 403, "policy_forbidden")
      assert %{baseline_revision: 2, owner_grants_revision: 2} = active()
    end
  end

  describe "GET /policy" do
    test "gives the owner both documents and the identity", %{key: key} do
      baseline()

      assert %{
               "mode" => "baseline",
               "target" => "exos-vz-1",
               "status" => "active",
               "policy" => identity,
               "baseline" => %{"revision" => 1, "document" => document},
               "owner_grants" => %{"issuer" => "owner", "not_permitted" => []} = owner_grants
             } = report(key)

      assert identity == active() |> Jason.encode!() |> Jason.decode!()
      assert document == fields("baseline")
      assert owner_grants["document"] == fields("owner_grants")
      assert owner_grants["activated_at"] <= now()
    end

    test "names owner grants that a later baseline does not permit", %{key: key} do
      start(mode: :baseline, issuer: "macus")
      wide = %{"grants" => [grant(%{"namespaces" => ["agents", "builds"]})]}
      {:ok, :activated} = Store.activate(json("baseline", wide))
      assert json_response(put_grants(key, grants(1, wide)), 200)
      builds = plan(%{namespace: "builds"})
      {:ok, policy} = Store.current()
      assert {:allow, _} = Policy.evaluate(policy, builds, nil, now())

      {:ok, :activated} = Store.activate(json("baseline", %{"revision" => 2}))
      {:ok, policy} = Store.current()
      assert {:deny, %{layer: :baseline}} = Policy.evaluate(policy, builds, nil, now())

      assert %{
               "status" => "active",
               "policy" => %{"baseline_revision" => 2, "owner_grants_revision" => 1},
               "owner_grants" => %{
                 "revision" => 1,
                 "not_permitted" => [
                   %{"entry" => "grants/agents-create", "fields" => ["namespaces"]}
                 ]
               }
             } = report(key)

      # The active revision again is still a document beyond the baseline.
      refused(put_grants(key, grants(1, wide)), 422, "policy_outside_baseline")
    end

    test "shows the owner a baseline without owner grants", %{key: key} do
      start(mode: :baseline, issuer: "macus")
      refused(read(key), 403, "policy_forbidden")
      refused(put_grants(key, grants(1)), 409, "policy_incomplete")
      {:ok, :activated} = Store.activate(json("baseline"))

      assert %{"status" => "policy_incomplete", "policy" => nil, "owner_grants" => nil} =
               report(key)

      assert json_response(put_grants(key, grants(1)), 200)
      assert %{"status" => "active"} = report(key)
    end

    test "gives an operator the active revisions without their contents", %{key: key} do
      baseline()
      Application.put_env(:exos, Audit, %{{"macus", "operator", target()} => ["journal.read"]})
      refused(read(key, "operator", ["policy.read"]), 403, "policy_forbidden")
      report = json_response(read(key, "operator", @operator), 200)
      assert %{"status" => "active", "policy" => %{"owner_grants_revision" => 1}} = report

      for name <- ["baseline", "owner_grants"] do
        assert %{"revision" => 1, "digest" => "sha256:" <> _} = report[name]
        refute is_map_key(report[name], "document") or is_map_key(report[name], "not_permitted")
      end

      refute inspect(report) =~ "agent:claude"
      refused(put_grants(key, grants(2), "operator"), 403, "policy_forbidden")
    end
  end

  describe "owner grants that name people" do
    setup do
      start_supervised!(%{id: :provider, start: {GovernedFixture, :start_link, [self()]}})

      for module <- [GovernedFixture.Write, GovernedFixture.Read],
          do: :ok = Registry.register(module)

      on_exit(fn -> Enum.each(GovernedFixture.operations(), &Registry.withdraw/1) end)
      projects = ["agents", "builds"]

      decide =
        for p <- projects,
            do: %{permissions: ["approvals.decide"], resources: %{"project" => p}}

      deputy = {"macus", "deputy", target(), "fixture.create", "1"}
      Application.put_env(:exos, Approvals, %{deputy => decide})

      people = fn names, projects ->
        %{
          "grants" => [GovernedFixture.grant(%{"namespaces" => ["agents", "builds"]})],
          "approvers" => [
            %{
              "principals" => names,
              "targets" => [target()],
              "operations" => GovernedFixture.operations(),
              "namespaces" => projects
            }
          ],
          "operator_readers" => [%{"principals" => names, "targets" => [target()]}]
        }
      end

      start(mode: :baseline, issuer: "macus")
      {:ok, :activated} = Store.activate(json("baseline", people.(["owner", "deputy"], projects)))
      {:ok, people: people}
    end

    # Gives the host an ID of its own, as a second target besides the one of the policy.
    defp own_host_id do
      {:ok, seed} = Keys.current()
      :ok = Keys.put(%{seed | host_id: "mac-1", targets: [target(), "mac-1"]})
      Process.put(:host, "mac-1")
    end

    # Starts the signer with a new key and returns the public one.
    defp sign_checkpoints(dir) do
      {:ok, handle, der} = MLDSA65.generate_key()
      {:ok, public} = MLDSA65.public_key(handle)
      file = Path.join(dir, "host.der")
      on_exit(fn -> File.rm(file) end)
      File.write!(file, der)
      start_supervised!({Signer, file: file})
      public
    end

    # `people`, and `names` as operator readers for the host ID.
    defp with_host_readers(people, names) do
      reader = %{"principals" => names, "targets" => ["mac-1"]}
      update_in(people["operator_readers"], &[reader | &1])
    end

    defp on_host(key, path, name \\ "deputy", scopes \\ ["journal.read"]),
      do: get(admitted(key, name, scopes, "GET", path, "", %{"target" => "mac-1"}), path)

    # Follows `more` as a gateway does and returns every entry it gets.
    defp journal(key, cursor) do
      page = json_response(on_host(key, "/journal?after=#{cursor}"), 200)
      # Reading adds an entry, so the last page is the one that ends after the tip it saw.
      if page["more"], do: page["entries"] ++ journal(key, page["after"]), else: page["entries"]
    end

    test "a reader named for the host ID has to name the target of a namespace",
         %{key: key, people: people} do
      own_host_id()
      names = with_host_readers(people.(["owner", "deputy"], ["agents"]), ["deputy"])
      {:ok, :activated} = Store.activate(json("baseline", Map.put(names, "revision", 2)))
      assert json_response(put_grants(key, grants(1, names)), 200)

      for target <- [target(), "mac-1"], namespace <- ["web", nil] do
        entry = %{kind: "refusal", target: target, namespace: namespace}
        {:ok, _} = Journal.append(Map.put(entry, :metadata, %{"marked" => true}))
      end

      # What has no target belongs to the host, which is `mac-1` here.
      {:ok, _} = Journal.append(%{kind: "refusal", metadata: %{"marked" => true}})

      for name <- ["web", "-", "unknown"] do
        refused(on_host(key, "/journal?namespace=#{name}"), 400, "invalid_request")
      end

      for target <- [target(), "mac-1"], {name, namespace} <- [{"web", "web"}, {"-", nil}] do
        path = "/journal?namespace=#{name}&target=#{target}"
        %{"entries" => entries, "filtered" => true} = json_response(on_host(key, path), 200)
        assert Enum.all?(entries, &(&1["namespace"] == namespace))
        marked = for %{"metadata" => %{"marked" => true}} = e <- entries, do: e["target"]
        host_too = if target == "mac-1" and name == "-", do: [nil], else: []
        assert marked == [target | host_too]
        assert Enum.all?(entries, &(&1["target"] in [target | host_too]))
      end

      path = "/journal?namespace=web&target=unknown"
      assert %{"entries" => [], "more" => false} = json_response(on_host(key, path), 200)

      # The feed and the executions have only the signed target, so it need not be named.
      for path <- ["/activity", "/executions"] do
        for more <- ["", "&target=mac-1"],
            do: assert(json_response(on_host(key, path <> "?namespace=web" <> more), 200))

        path = path <> "?namespace=web&target=" <> target()
        refused(on_host(key, path), 400, "invalid_request")
      end
    end

    defp caller(name, scopes),
      do: %{gateway: "macus", principal: name, target: target(), scopes: scopes}

    defp propose(project) do
      agent = caller("agent:claude", ["incus.write"])
      input = %{"project" => project, "name" => "web"}
      {:ok, %{result: plan}} = Dispatcher.dry_run(agent, "fixture.create", "1", input)
      {agent, input, plan}
    end

    test "an approver decides for the named project and no other", %{key: key, people: people} do
      deputy = caller("deputy", ["approvals.decide"])
      assert json_response(put_grants(key, grants(1, people.(["owner"], ["agents"]))), 200)
      {agent, input, plan} = propose("agents")
      assert {:error, :approval_required} = Approvals.decide(deputy, plan, :approve)

      both = people.(["deputy"], ["agents"])
      both = update_in(both["approvers"], &(&1 ++ people.(["owner"], ["builds"])["approvers"]))
      assert json_response(put_grants(key, grants(2, both)), 200)
      {_, _, builds} = propose("builds")
      assert {:error, :approval_required} = Approvals.decide(deputy, builds, :approve)
      assert {:ok, :approve} = Approvals.decide(deputy, plan, :approve)

      # The owner withdraws the grant before the approved call arrives.
      assert json_response(put_grants(key, grants(3, %{"grants" => [], "approvers" => []})), 200)

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(agent, "fixture.create", "1", input, plan.approval_id)

      assert %{"policy" => %{"baseline_revision" => 1, "owner_grants_revision" => 3}} =
               List.last(entries("capability_denied"))

      refute_received {:called, _, _}
    end

    test "an operator reader reads the target's journal while the policy names them",
         %{key: key, people: people} do
      own_host_id()

      journal = fn scopes ->
        get(admitted(key, "deputy", scopes, "GET", "/journal", "", %{}), "/journal")
      end

      assert json_response(put_grants(key, grants(1, people.(["owner"], ["agents"]))), 200)
      refused(journal.(["journal.read"]), 403, "journal_forbidden")
      agent = caller("agent:claude", ["incus.write"])
      input = %{"project" => "agents", "name" => "web"}

      {:error, %{correlation_id: correlation}} =
        Dispatcher.dispatch(agent, "fixture.create", "1", input)

      {:ok, _} = Journal.append(%{kind: "journal", principal: "system:exos", metadata: %{}})

      assert json_response(put_grants(key, grants(2, people.(["deputy"], ["agents"]))), 200)
      refused(journal.([]), 403, "journal_forbidden")
      %{"entries" => seen} = json_response(journal.(["journal.read"]), 200)
      principals = Enum.map(seen, & &1["principal"])
      assert "owner" in principals
      assert Enum.any?(seen, &(&1["metadata"]["event"] == "owner_grants"))

      # The host's own entries and its checkpoints need a name for the host ID, and sealed
      # content needs host configuration.
      assert Enum.all?(seen, &(&1["target"] == target()))
      sealed = Enum.find(seen, &(&1["metadata"]["event"] == "owner_grants"))["sequence"]

      for {path, code} <- [
            {"/journal/checkpoint", "journal_forbidden"},
            {"/journal/#{sealed}/content", "journal_content_forbidden"}
          ] do
        scopes = ["journal.content.read", "journal.read"]
        refused(get(admitted(key, "deputy", scopes, "GET", path, "", %{}), path), 403, code)
      end

      operator = caller("deputy", ["journal.read"])
      assert {:ok, [_ | _]} = Audit.lookup(operator, correlation)
      assert {:error, :unavailable} = Audit.lookup(%{operator | scopes: []}, correlation)

      # Reading ends with the grant, and while the policy cannot be used.
      assert json_response(put_grants(key, grants(3, people.(["owner"], ["agents"]))), 200)
      refused(journal.(["journal.read"]), 403, "journal_forbidden")

      assert {:error, :unavailable} = Audit.lookup(operator, correlation)
    end

    @tag :tmp_dir
    test "a reader named for the host ID can verify the whole journal until the name is gone",
         %{key: key, people: people, tmp_dir: dir} do
      own_host_id()
      public = sign_checkpoints(dir)

      names = with_host_readers(people.(["owner", "deputy"], ["agents"]), ["deputy"])
      {:ok, :activated} = Store.activate(json("baseline", Map.put(names, "revision", 2)))
      paths = ["/journal", "/journal/checkpoint"]

      forbidden = fn paths ->
        for p <- paths, do: refused(on_host(key, p), 403, "journal_forbidden")
      end

      # The baseline alone gives nothing, and neither does a name for the target.
      assert json_response(put_grants(key, grants(1, people.(["deputy"], ["agents"]))), 200)
      forbidden.(paths)

      # Entries of the policy's target, of another target and of none, on more than one page.
      agent = caller("agent:claude", ["incus.write"])
      input = %{"project" => "agents", "name" => "web"}
      {:error, _} = Dispatcher.dispatch(agent, "fixture.create", "1", input)
      {:error, _} = Dispatcher.dispatch(%{}, "fixture.create", "1", input)
      {:ok, sealed} = Content.seal("sealed")
      {:ok, elsewhere} = Journal.append(%{kind: "request", target: "other", content: sealed})
      for _ <- 1..70, do: {:ok, _} = Journal.append(%{kind: "journal", metadata: %{}})

      assert json_response(put_grants(key, grants(2, names)), 200)
      first = json_response(on_host(key, "/journal/checkpoint"), 200)
      entries = journal(key, 0)
      assert Enum.map(entries, & &1["sequence"]) == Enum.to_list(1..length(entries))
      targets = entries |> Enum.map(& &1["target"]) |> Enum.uniq() |> Enum.sort()
      assert targets == [nil, target(), "mac-1", "other"] |> Enum.sort()
      upto = fn entries, cp -> Enum.take_while(entries, &(&1["sequence"] <= cp["sequence"])) end
      assert :ok = Checkpoint.advance("mac-1", public, nil, first, upto.(entries, first))

      {:error, _} = Dispatcher.dispatch(agent, "fixture.create", "1", input)
      second = json_response(on_host(key, "/journal/checkpoint"), 200)
      next = journal(key, first["sequence"])
      assert :ok = Checkpoint.advance("mac-1", public, first, second, upto.(next, second))

      # The same reader on the target sees what a reader named only for that sees.
      path = "/journal?after=#{first["sequence"]}"
      on_target = &get(admitted(key, "deputy", ["journal.read"], "GET", &1, "", %{}), &1)
      page = json_response(on_target.(path), 200)
      assert Enum.all?(page["entries"], &(&1["target"] == target()))
      refused(on_target.("/journal/checkpoint"), 403, "journal_forbidden")

      # No sealed content, also with the signed scope.
      both = ["journal.content.read", "journal.read"]
      content = fn n -> on_host(key, "/journal/#{n}/content", "deputy", both) end
      refused(content.(elsewhere.sequence), 403, "journal_content_forbidden")

      # The host's content grant covers what it covered before: the host, not another target.
      {:ok, sealed} = Content.seal("sealed")
      {:ok, own} = Journal.append(%{kind: "request", target: "mac-1", content: sealed})
      refused(content.(own.sequence), 403, "journal_content_forbidden")
      Application.put_env(:exos, Audit, %{{"macus", "deputy", "mac-1"} => both})
      refused(content.(elsewhere.sequence), 403, "journal_content_forbidden")
      assert %{"sealed" => _} = json_response(content.(own.sequence), 200)
      Application.delete_env(:exos, Audit)

      # Without the signed scope, and for everybody else, there is nothing to read.
      for path <- paths do
        refused(on_host(key, path, "deputy", ["executions.read"]), 403, "journal_forbidden")

        for name <- ["owner", "agent:claude"],
            do: refused(on_host(key, path, name), 403, "journal_forbidden")
      end

      assert json_response(put_grants(key, grants(3, people.(["deputy"], ["agents"]))), 200)
      forbidden.(paths)

      # The same when a document that names the reader is no longer valid.
      timed = Map.put(names, "expires_at", now() + 60 * @minute)
      assert json_response(put_grants(key, grants(4, timed)), 200)
      assert json_response(on_host(key, "/journal"), 200)
      shift(61 * @minute)
      forbidden.(paths)
    end

    @tag :tmp_dir
    test "nobody reads on the host ID while the policy cannot be read",
         %{key: key, people: people, tmp_dir: dir} do
      own_host_id()
      sign_checkpoints(dir)
      names = with_host_readers(people.(["owner", "deputy"], ["agents"]), ["deputy"])
      {:ok, :activated} = Store.activate(json("baseline", Map.put(names, "revision", 2)))
      assert json_response(put_grants(key, grants(1, names)), 200)
      {:ok, _} = Journal.append(%{kind: "journal", target: "other", metadata: %{}})
      {:ok, _} = Journal.append(%{kind: "journal", metadata: %{}})

      # Host configuration names both for the host ID, and the policy only the deputy.
      grants = for name <- ["deputy", "owner"], do: {{"macus", name, "mac-1"}, ["journal.read"]}
      Application.put_env(:exos, Audit, Map.new(grants))

      seen = fn name ->
        page = json_response(on_host(key, "/journal", name), 200)
        page["entries"] |> Enum.map(& &1["target"]) |> Enum.uniq() |> Enum.sort()
      end

      assert seen.("deputy") == Enum.sort([nil, "mac-1", "other", target()])
      assert seen.("owner") == Enum.sort([nil, "mac-1"])

      unavailable = fn ->
        for path <- ["/journal", "/journal/checkpoint"], name <- ["deputy", "owner"] do
          capture_log(fn ->
            error = json_response(on_host(key, path, name), 503)["error"]
            assert %{"code" => "journal_unavailable", "retryable" => true} = error
          end)
        end
      end

      # So the errors below do not come from the signer.
      for name <- ["deputy", "owner"],
          do: assert(json_response(on_host(key, "/journal/checkpoint", name), 200))

      Repo.query!("ALTER TABLE policy_revisions RENAME TO unreadable")
      unavailable.()
      Application.delete_env(:exos, Audit)
      unavailable.()
      Repo.query!("ALTER TABLE unreadable RENAME TO policy_revisions")
      assert seen.("deputy") == Enum.sort([nil, "mac-1", "other", target()])
    end

    test "the policy is for the host of the seed, and its grants for the target",
         %{key: key, people: people} do
      stop_supervised!(Store)
      own_host_id()
      start_supervised!({Store, mode: :baseline, issuer: "macus"})
      names = with_host_readers(people.(["owner"], ["agents"]), ["owner"])
      host = %{"target" => "mac-1"}
      document = fn target -> grants(1, Map.put(names, "target", target)) end
      # The baseline of the setup is for the target, so it ended with its installation.
      baseline = names |> Map.merge(host) |> Map.put("revision", 1)
      {:ok, :activated} = Store.activate(json("baseline", baseline))

      # Neither the signature nor the document can name the target.
      signed = &put_grants(key, document.(&1), "owner", @owner, %{"target" => &2})
      refused(signed.("mac-1", target()), 422, "policy_wrong_target")
      refused(signed.(target(), "mac-1"), 422, "policy_wrong_target")
      assert %{"result" => "activated"} = json_response(signed.("mac-1", "mac-1"), 200)
      refused(read(key), 422, "policy_wrong_target")

      assert %{"mode" => "baseline", "target" => "mac-1", "status" => "active"} =
               json_response(read(key, "owner", @owner, host), 200)

      # The agent and the approver work on the target.
      {_, _, %{approval_id: id}} = propose("agents")

      see =
        get(
          admitted(key, "owner", ["journal.read"], "GET", "/executions", "", %{}),
          "/executions"
        )

      assert %{"approvals" => [%{"approval_id" => ^id}]} = json_response(see, 200)
      assert json_response(on_host(key, "/journal", "owner"), 200)

      # On another host nothing of it is left, for the owner and the agent.
      {:ok, seed} = Keys.current()
      :ok = Keys.put(%{seed | host_id: "mac-2", targets: [target(), "mac-2"]})
      Process.put(:host, "mac-2")
      :sys.get_state(Store)
      elsewhere = %{"target" => "mac-2"}
      refused(read(key, "owner", @owner, elsewhere), 403, "policy_forbidden")

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dry_run(
                 caller("agent:claude", ["incus.write"]),
                 "fixture.create",
                 "1",
                 %{
                   "project" => "agents",
                   "name" => "web"
                 }
               )

      assert %{"policy_reason" => "policy_incomplete"} = List.last(entries("capability_denied"))
    end

    test "an operator reader finds governed requests in the snapshot and the feed",
         %{key: key, people: people} do
      see = fn path ->
        get(admitted(key, "deputy", ["journal.read"], "GET", path, "", %{}), path)
      end

      assert json_response(put_grants(key, grants(1, people.(["deputy"], ["agents"]))), 200)
      {_, _, %{approval_id: id}} = propose("agents")

      assert %{"approvals" => [%{"approval_id" => ^id} = pending]} =
               json_response(see.("/executions"), 200)

      assert %{"events" => [%{"event" => "approval", "payload" => ^pending}]} =
               json_response(see.("/activity"), 200)

      # Being named without the signed scope shows nothing.
      for path <- ["/executions", "/activity"] do
        conn = get(admitted(key, "deputy", ["executions.read"], "GET", path, "", %{}), path)
        refused(conn, 403, "execution_forbidden")
      end

      assert json_response(put_grants(key, grants(2, people.(["owner"], ["agents"]))), 200)

      for path <- ["/executions", "/activity"],
          do: refused(see.(path), 403, "execution_forbidden")
    end
  end

  describe "a policy that cannot be used" do
    test "keeps its clock hold, and the owner can see why", %{key: key} do
      baseline(%{"expires_at" => now() + 60 * @minute})
      identity = active()
      shift(-10 * @minute)
      refused(put_grants(key, grants(2)), 409, "policy_clock_unreliable")
      shift(0)
      # The clock is right again, but only the provisioner ends the hold.
      refused(put_grants(key, grants(2)), 409, "policy_clock_unreliable")

      assert %{
               "status" => "clock_unreliable",
               "policy" => nil,
               "owner_grants" => %{"revision" => 1}
             } =
               report(key)

      {:ok, :unchanged} = Store.activate(Repo.get_by!(Revision, kind: :baseline).document)
      assert active() == identity
      assert json_response(put_grants(key, grants(2)), 200)
    end

    test "owner grants with an expiry move the clock mark and do not end its hold", %{key: key} do
      baseline()
      mark = fn -> Repo.one!(Policy.Installation).clock_high_water end
      shift(5 * @minute)
      timed = %{"expires_at" => now() + 60 * @minute}
      before = mark.()
      assert json_response(put_grants(key, grants(2, timed)), 200)
      assert mark.() >= before + 5 * @minute
      shift(0)
      assert %{"status" => "clock_unreliable"} = report(key)
      assert json_response(put_grants(key, grants(3, timed)), 200)
      assert %{"status" => "clock_unreliable"} = report(key)
    end

    test "an expired baseline designates nobody", %{key: key} do
      baseline(%{"expires_at" => now() + 60 * @minute})
      shift(61 * @minute)
      refused(put_grants(key, grants(2)), 409, "policy_baseline_not_valid")
      assert %{"status" => "policy_not_valid", "policy" => nil} = report(key)
    end

    test "activates nothing unless the journal entry commits too", %{key: key} do
      baseline()
      identity = active()
      bytes = grants(2)

      Repo.query!("""
      CREATE TRIGGER block_change BEFORE INSERT ON journal_entries
      WHEN NEW.kind = 'policy' AND json_extract(NEW.metadata, '$.event') = 'owner_grants'
      BEGIN SELECT RAISE(ABORT, 'blocked'); END
      """)

      capture_log(fn -> refused(put_grants(key, bytes), 503, "policy_unavailable") end)
      assert active() == identity
      assert %{"owner_grants" => %{"revision" => 1}} = report(key)
      Repo.query!("DROP TRIGGER block_change")
      assert %{"result" => "activated"} = json_response(put_grants(key, bytes), 200)
    end

    test "is not reported from a database that cannot be read", %{key: key} do
      baseline()
      Repo.query!("ALTER TABLE policy_revisions RENAME TO unreadable")
      refused(read(key), 503, "policy_unavailable")
      Repo.query!("ALTER TABLE unreadable RENAME TO policy_revisions")
      assert %{"status" => "active"} = report(key)
    end

    test "changes nothing after the signed deadline, however long the write waited" do
      baseline()
      identity = active()
      caller = Map.put(caller("owner", @owner), :deadline, now() + 200)
      late = fn -> Process.sleep(300) end
      assert {:error, :assertion_expired} = while_waiting(grants(2), caller, late)
      assert active() == identity
      assert owner_changes() == []
    end

    test "an owner document expiring during the namespace writes rolls back the change" do
      baseline()
      identity = active()
      clock = Process.get(:clock)
      handler = make_ref()

      expire = fn _, _, %{query: query, params: params}, _ ->
        if query =~ ~s(INSERT INTO "journal_entries") and "agents" in params,
          do: :atomics.put(clock, 1, 2 * @minute)
      end

      :ok = :telemetry.attach(handler, [:ex_os, :repo, :query], expire, nil)
      on_exit(fn -> :telemetry.detach(handler) end)
      bytes = grants(2, %{"expires_at" => now() + @minute, "grants" => []})
      result = OwnerGrants.replace(caller("owner", @owner), bytes)
      assert :atomics.get(clock, 1) == 2 * @minute
      assert {:error, :policy_not_valid} = result
      assert active() == identity
      assert owner_changes() == []
    end

    test "changes nothing when the baseline or the document ends while the write waits" do
      timed = %{"expires_at" => now() + 60 * @minute}
      baseline(timed)
      caller = Map.put(caller("owner", @owner), :deadline, now() + @minute)
      late = fn -> shift(61 * @minute) end

      # The provisioner sets the clock right again after each case.
      renew = fn revision, overrides ->
        shift(0)
        renewed = json("baseline", Map.put(overrides, "revision", revision))
        {:ok, :activated} = Store.activate(renewed)
      end

      assert {:error, :policy_baseline_not_valid} = while_waiting(grants(2), caller, late)
      renew.(2, timed)
      same = json("owner_grants")
      assert {:error, :policy_baseline_not_valid} = while_waiting(same, caller, late)
      renew.(3, timed)

      # A clock that goes back meanwhile cannot tell whether the baseline has ended.
      back = fn -> shift(-10 * @minute) end
      assert {:error, :clock_unreliable} = while_waiting(grants(2), caller, back)
      renew.(4, %{})
      assert {:error, :policy_not_valid} = while_waiting(grants(2, timed), caller, late)
      assert %{baseline_revision: 4, owner_grants_revision: 1} = active()
      assert owner_changes() == []
    end

    test "is not reported after the signed deadline, however long the read took", %{key: key} do
      baseline()
      stall(600)
      conn = read(key, "owner", @owner, %{"deadline" => now() + 500})
      stall(0)
      refute conn.resp_body =~ "agents-create"
      refused(conn, 401, "assertion_expired")
    end

    test "can still be narrowed without a reader key", %{key: key, public: public} do
      baseline()
      :ok = Keys.put(seed_without_reader(public))
      assert json_response(put_grants(key, grants(2, %{"grants" => []})), 200)
      assert %{content_sha256: nil} = Repo.one!(changes())
      assert %{owner_grants_revision: 2} = active()
    end
  end

  describe "other modes" do
    test "refuse both routes and keep their policy", %{key: key} do
      start(mode: :standalone, issuer: "operator")
      {:ok, :activated} = Store.activate(json("standalone"))
      identity = active()
      Application.put_env(:exos, Audit, %{{"macus", "owner", target()} => ["journal.read"]})

      for scopes <- [@owner, @owner ++ @operator] do
        scopes = Enum.uniq(scopes)
        refused(put_grants(key, grants(1), "owner", scopes), 409, "policy_wrong_mode")
        refused(read(key, "owner", scopes), 409, "policy_wrong_mode")
      end

      assert active() == identity
      :ok = stop_supervised(Store)
      {authority, private} = keypair()
      start(mode: :enrolled, issuer: "opsmaru", generation: 3, keys: %{"k1" => authority})
      central = json("central")
      {:ok, signature} = Teals.MLDSA65.sign(private, Policy.Authority.policy_message(central))
      {:ok, :activated} = Store.activate(central, %{key_id: "k1", signature: signature})
      refused(put_grants(key, grants(1)), 409, "policy_wrong_mode")
      refused(read(key), 409, "policy_wrong_mode")
      assert [%{kind: :central, revision: 1}] = elem(Store.snapshot(), 1).documents
      refute Repo.get_by(Revision, kind: :owner_grants)
    end

    test "a policy for another target of the host is not served", %{key: key, public: public} do
      :ok = Keys.put(%{seed(public) | targets: [target(), "exos-vz-2"]})
      baseline()
      other = %{"target" => "exos-vz-2"}
      refused(read(key, "owner", @owner, other), 422, "policy_wrong_target")
      refused(put_grants(key, grants(2), "owner", @owner, other), 422, "policy_wrong_target")
      assert %{owner_grants_revision: 1} = active()
    end

    test "without a mode the routes do not exist and use up nothing", %{key: key} do
      unknown = json_response(get(build_conn(), "/policy/nothing"), 404)

      for {method, path, bytes} <- [{"GET", "/policy", ""}, {"PUT", @path, grants(1)}] do
        conn = admitted(key, "owner", @owner, method, path, bytes, %{})
        call = if method == "PUT", do: &put(&1, path, bytes), else: &get(&1, path)
        assert json_response(call.(conn), 404) == unknown
        assert json_response(call.(conn), 404) == unknown
      end

      assert entries("refusal") == []
    end
  end

  defp changes do
    import Ecto.Query

    from e in Entry,
      where: e.kind == "policy" and e.gateway == "macus" and is_nil(e.namespace),
      order_by: e.sequence
  end

  defp owner_changes, do: changes() |> Repo.all() |> Enum.map(&Journal.metadata/1)
end
