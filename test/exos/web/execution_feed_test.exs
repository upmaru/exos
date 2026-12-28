defmodule ExOS.Web.ExecutionFeedTest do
  @moduledoc "The target snapshot, replay of the feed and recovery, over the signed gateway API."
  use ExOS.ConnCase

  import Ecto.Query, only: [from: 2]
  import ExOS.JournalFixtures, only: [cut!: 4, drop_contents: 0, expire_claims: 0, tip: 0]

  alias ExOS.{Admission, Dispatcher, Executions, Journal, Repo, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approvals, Audit, Registry}
  alias ExOS.Executions.{Execution, Snapshot}
  alias ExOS.Gateway.Keys
  alias ExOS.GatewayReadFixture, as: Read
  alias ExOS.Journal.{Entry, Writer}

  defmodule Remove do
    @moduledoc "A destructive operation on the same resource."
    @behaviour ExOS.Capability

    @impl true
    def descriptor do
      Map.merge(Read.descriptor(), %{
        operation_id: "fixture.remove",
        effects: :destructive,
        approval: :required,
        idempotent: false,
        rollback: :unsupported
      })
    end

    @impl true
    def execute(_, _), do: {:ok, %{"value" => "removed"}}
  end

  # Without a provider this operation only gets its receipt, so it stays `recorded`.
  @open "incus_instance_create"
  @routes ~w(/executions /activity)

  @scopes %{
    "operator" => ["journal.read"],
    "owner" => ["executions.read"],
    "other" => ["executions.read"],
    "unrelated" => ["executions.read"],
    "reviewer" => ["approvals.decide"]
  }

  setup do
    keys = [Audit, Approvals, :approval_ttl_ms, :snapshot_ttl_ms]
    previous = for k <- keys, do: {k, Application.fetch_env(:exos, k)}
    {public, key} = keypair()
    :ok = Keys.put(seed(public))
    Read.install()
    :ok = Registry.register(Remove)

    on_exit(fn ->
      Registry.withdraw("fixture.remove")
      Keys.put({:error, :no_seed})

      Enum.each(previous, fn
        {k, {:ok, value}} -> Application.put_env(:exos, k, value)
        {k, :error} -> Application.delete_env(:exos, k)
      end)
    end)

    grants(Audit, %{actor("operator") => ["journal.read"]})
    submit = [{"fixture.read", "1", Read.input()}, {@open, "1", Read.input()}]
    own = %{read_own: true, submit: submit}
    readers = for name <- ["owner", "other", "unrelated"], do: {actor(name), own}
    grants(Executions, Map.new(readers))
    decide = [%{permissions: ["approvals.decide"], resources: Read.input()}]
    grants(Approvals, %{operation("reviewer", "fixture.remove") => decide})
    read = [%{permissions: ["fixture.read"], resources: Read.input()}]

    callers = for n <- ["owner", "other"], id <- ["read", "remove"], do: {n, "fixture." <> id}
    grants(Dispatcher, Map.new(callers, fn {name, id} -> {operation(name, id), read} end))

    {:ok, key: key, public: public}
  end

  defp grants(module, value), do: Application.put_env(:exos, module, value)
  defp actor(name, target \\ host_id()), do: {"macus", name, target}
  defp operation(name, id), do: {"macus", name, host_id(), id, "1"}

  defp request(key, name, method, path, bytes, overrides) do
    headers = if method == "POST", do: [{"content-type", "application/json"}], else: []
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    signed =
      %{
        "host" => "macus.internal",
        "method" => method,
        "path" => path,
        "principal" => name,
        "api_version" => "1",
        "scopes" => Map.fetch!(@scopes, name),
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

    conn = Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
    if method == "POST", do: post(conn, path, bytes), else: get(conn, path)
  end

  defp read(key, name, path, overrides \\ %{}),
    do: request(key, name, "GET", path, "", overrides)

  defp ok(conn) do
    body = json_response(conn, 200)
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    body
  end

  defp refused(conn, status, code) do
    assert %{"error" => %{"code" => ^code} = error} = json_response(conn, status)
    error
  end

  defp submit(key, name \\ "owner", operation \\ "fixture.read", target \\ host_id()) do
    step = %{
      "step_id" => "step",
      "operation_id" => operation,
      "contract_version" => "1",
      "input" => Read.input()
    }

    body = %{"dispatch_id" => assertion_id(), "nonce" => nonce(), "steps" => [step]}
    scopes = %{"scopes" => Read.scopes(), "target" => target}
    conn = request(key, name, "POST", "/executions", Jason.encode!(body), scopes)
    json_response(conn, 202)
  end

  defp propose(name \\ "owner") do
    caller = %{gateway: "macus", principal: name, target: host_id(), scopes: ["fixture.read"]}
    {:ok, %{result: plan}} = Dispatcher.dry_run(caller, "fixture.remove", "1", Read.input())
    plan
  end

  defp decide(plan, decision) do
    reviewer = %{gateway: "macus", principal: "reviewer", target: host_id()}
    scopes = %{scopes: ["approvals.decide"]}
    {:ok, ^decision} = Approvals.decide(Map.merge(reviewer, scopes), plan, decision)
  end

  # Ends a receipt that never started, as a dispatcher that denies it would.
  defp deny(%{"execution_id" => id}) do
    e = Repo.get!(Execution, id)

    attrs = %{
      kind: "capability_denied",
      gateway: e.gateway,
      principal: e.principal,
      target: e.target,
      metadata: %{"execution_id" => id, "step_id" => e.step_id, "code" => "unavailable"}
    }

    {:ok, entry} = Writer.run(fn -> Audit.append_and_project(attrs, now()) end)
    entry.sequence
  end

  defp pages(key, name, between \\ fn _ -> :ok end, path \\ "/executions", all \\ []) do
    page = key |> read(name, path) |> ok()
    all = [page | all]

    if page["next"] do
      between.(length(all))
      pages(key, name, between, "/executions?next=" <> page["next"], all)
    else
      Enum.reverse(all)
    end
  end

  defp events(key, name, path) do
    page = key |> read(name, path) |> ok()
    assert page["more"] == false
    for %{"event" => event, "payload" => payload} <- page["events"], do: {event, payload}
  end

  defp ids(rows, field \\ "execution_id"), do: Enum.map(rows, & &1[field])
  defp count(kind), do: Repo.aggregate(from(e in Entry, where: e.kind == ^kind), :count)

  # As retention would, once a gateway could acknowledge it.
  defp cut(key, through) do
    drop_contents()
    expire_claims()
    %{manifest: %{"sequence" => ^through}} = cut!(host_id(), keypair(), key, through)
  end

  describe "visibility" do
    setup %{key: key} do
      mine = submit(key)
      theirs = submit(key, "other")
      plan = propose()
      {:ok, mine: mine, theirs: theirs, plan: plan}
    end

    test "decides which executions and approvals a snapshot and the feed show", context do
      %{key: key, mine: %{"execution_id" => mine}, theirs: %{"execution_id" => theirs}} = context
      approval = context.plan.approval_id

      for {name, executions, approvals} <- [
            {"operator", [mine, theirs], [approval]},
            {"owner", [mine], []},
            {"other", [theirs], []},
            {"unrelated", [], []},
            {"reviewer", [], [approval]}
          ] do
        assert [page] = pages(key, name)
        assert Enum.sort(ids(page["executions"])) == Enum.sort(executions), name
        assert ids(page["approvals"], "approval_id") == approvals, name

        feed = events(key, name, "/activity?after=0")
        seen = for {"execution", e} <- feed, uniq: true, do: e["execution_id"]
        assert seen == executions, name
        assert Enum.count(feed, &(elem(&1, 0) == "execution")) == 3 * length(executions)
        assert for({"approval", e} <- feed, do: e["approval_id"]) == approvals, name
      end
    end

    test "decides who reads one execution and its events", context do
      %{key: key, mine: %{"execution_id" => mine} = receipt} = context
      last = receipt["journal_sequence"]

      for name <- ["operator", "owner"] do
        status = key |> read(name, "/executions/#{mine}") |> ok()
        assert status == Map.delete(receipt, "result")

        assert events(key, name, "/executions/#{mine}/events?after=#{last - 2}") == [
                 {"execution",
                  %{"execution_id" => mine, "sequence" => last - 1, "stage" => "running"}},
                 {"execution",
                  %{"execution_id" => mine, "sequence" => last, "stage" => "succeeded"}}
               ]
      end

      for id <- [mine, UUIDv7.generate(), "1"], path <- ["", "/events"] do
        conn = read(key, "unrelated", "/executions/#{id}#{path}")
        refused(conn, 404, "execution_not_found")
      end

      # An approver alone reads no execution, whether it exists or not.
      for id <- [mine, UUIDv7.generate()], path <- ["", "/events"] do
        conn = read(key, "reviewer", "/executions/#{id}#{path}")
        refused(conn, 403, "execution_forbidden")
      end
    end

    test "shows an approver only what they can decide now", %{key: key, plan: plan} do
      expected = %{
        "approval_id" => plan.approval_id,
        "status" => "pending",
        "operation_id" => "fixture.remove",
        "contract_version" => "1",
        "expires_at" => plan.expires_at
      }

      [page] = pages(key, "reviewer")
      assert [%{"plan_sha256" => digest, "sequence" => sequence} = pending] = page["approvals"]
      assert Map.drop(pending, ["plan_sha256", "sequence"]) == expected
      assert %Entry{kind: "approval_requested"} = entry = Repo.get!(Entry, sequence)
      assert Journal.metadata(entry)["plan_sha256"] == digest
      assert events(key, "reviewer", "/activity") == [{"approval", pending}]

      decide(plan, :deny)
      assert [%{"approvals" => []}] = pages(key, "reviewer")
      assert events(key, "reviewer", "/activity") == []

      # An operator follows the request to its end.
      assert [%{"approvals" => []}] = pages(key, "operator")
      feed = for {"approval", e} <- events(key, "operator", "/activity"), do: e
      assert [^pending, %{"status" => "denied", "sequence" => last} = denied] = feed
      assert last > sequence
      assert Map.keys(denied) == ["approval_id", "sequence", "status"]
    end

    test "needs a grant as well as the scope", %{key: key, mine: %{"execution_id" => id}} do
      paths = @routes ++ ["/executions/#{id}", "/executions/#{id}/events"]
      wide = %{"scopes" => ["approvals.decide", "executions.read", "journal.read"]}
      for module <- [Audit, Approvals, Executions], do: grants(module, %{})
      for path <- paths, do: refused(read(key, "owner", path, wide), 403, "execution_forbidden")
    end

    test "gives the operator view only for the scope and the grant together", context do
      %{key: key, theirs: %{"execution_id" => theirs}} = context
      grant = %{actor("owner") => ["journal.read"]}

      view = fn grants, scopes ->
        grants(Audit, grants)
        signed = %{"scopes" => scopes}
        page = key |> read("owner", "/executions", signed) |> ok()
        feed = key |> read("owner", "/activity", signed) |> ok()

        codes =
          for path <- ["", "/events"],
              do: read(key, "owner", "/executions/#{theirs}#{path}", signed).status

        {page["executions"], page["approvals"], feed["events"], codes}
      end

      own = view.(%{}, ["executions.read"])
      assert {[_], [], [_, _, _], [404, 404]} = own
      assert view.(%{}, ["approvals.decide", "executions.read", "journal.read"]) == own
      assert view.(grant, ["executions.read"]) == own
      assert {[_, _], [_], [_, _, _, _, _, _, _], [200, 200]} = view.(grant, ["journal.read"])

      grants(Audit, %{})
      alone = %{"scopes" => ["journal.read"]}

      for path <- @routes,
          do: refused(read(key, "owner", path, alone), 403, "execution_forbidden")
    end

    test "tells an approver nothing about the request but its preview fields", context do
      %{key: key, plan: plan, mine: %{"execution_id" => mine}} = context
      own = Application.fetch_env!(:exos, Executions)
      grants(Executions, Map.put(own, actor("reviewer"), %{read_own: true, submit: []}))

      fields =
        ~w(approval_id contract_version expires_at operation_id plan_sha256 sequence status)

      # Also as a submitter, whose own history is empty.
      for scopes <- [["approvals.decide"], ["approvals.decide", "executions.read"]] do
        signed = %{"scopes" => scopes}
        page = read(key, "reviewer", "/executions", signed)
        feed = read(key, "reviewer", "/activity", signed)
        assert %{"executions" => [], "approvals" => [pending]} = ok(page)
        assert %{"events" => [%{"event" => "approval", "payload" => ^pending}]} = ok(feed)
        assert pending["approval_id"] == plan.approval_id
        assert Enum.sort(Map.keys(pending)) == fields

        # The submitter, the input, a result and the execution of the same caller.
        for conn <- [page, feed],
            secret <- ["owner", "alpha", "private-result", mine],
            do: refute(conn.resp_body =~ secret)
      end

      signed = %{"scopes" => ["approvals.decide", "executions.read"]}

      for path <- ["", "/events"] do
        conn = read(key, "reviewer", "/executions/#{mine}#{path}", signed)
        refused(conn, 404, "execution_not_found")
      end
    end
  end

  test "replay gives executions and approvals of one page distinct sequences", %{key: key} do
    submit(key)
    plan = propose()
    submit(key, "other")
    decide(plan, :deny)
    submit(key)

    page = events(key, "operator", "/activity?after=0")
    kinds = page |> Enum.map(&elem(&1, 0)) |> Enum.dedup()
    assert kinds == ~w(execution approval execution approval execution)
    sequences = for {_, event} <- page, do: event["sequence"]
    assert sequences == sequences |> Enum.sort() |> Enum.uniq()

    for {sequence, index} <- Enum.with_index(sequences, 1),
        do:
          assert(events(key, "operator", "/activity?after=#{sequence}") == Enum.drop(page, index))
  end

  test "the feed keeps the order of interleaved executions", %{key: key} do
    %{"execution_id" => a} = first = submit(key, "owner", @open)
    %{"execution_id" => b} = second = submit(key, "other", @open)
    deny(second)
    deny(first)

    feed = for {"execution", e} <- events(key, "operator", "/activity"), do: e
    stages = [{a, "recorded"}, {b, "recorded"}, {b, "denied"}, {a, "denied"}]
    assert Enum.map(feed, &{&1["execution_id"], &1["stage"]}) == stages
    sequences = Enum.map(feed, & &1["sequence"])
    assert sequences == sequences |> Enum.sort() |> Enum.uniq()

    # The same number orders the events of one execution, and its status names the last.
    assert for({_, e} <- events(key, "operator", "/executions/#{a}/events"), do: e["sequence"]) ==
             [hd(sequences), List.last(sequences)]

    status = key |> read("operator", "/executions/#{a}") |> ok()
    assert status["journal_sequence"] == List.last(sequences)
  end

  test "replay crosses pages that show nothing", %{key: key} do
    for _ <- 1..70, do: {:ok, _} = Journal.append(%{kind: "unrelated"})
    %{"execution_id" => id} = submit(key)

    assert %{"events" => [], "after" => 64, "more" => true} =
             key |> read("owner", "/activity?after=0") |> ok()

    assert [{_, %{"execution_id" => ^id}}, _, _] = events(key, "owner", "/activity?after=64")
    # A cursor at or past the end stays where it is.
    end_ = tip() + 100
    assert %{"events" => [], "after" => ^end_} = ok(read(key, "owner", "/activity?after=#{end_}"))
  end

  describe "a snapshot over several pages" do
    test "keeps every pending approval while events arrive", %{key: key} do
      plans = for _ <- 1..70, do: propose()
      receipts = for _ <- 1..3, do: submit(key, "owner", @open)

      for name <- ["reviewer", "operator"] do
        parent = self()

        between = fn
          1 ->
            deny(submit(key, "owner", @open))
            send(parent, {:late, propose()})

          _ ->
            :ok
        end

        [first | _] = pages = pages(key, name, between)
        assert length(pages) >= 3
        assert_receive {:late, late}

        # Every page has the first one's sequence, and nothing after it.
        assert pages |> Enum.map(& &1["sequence"]) |> Enum.uniq() == [first["sequence"]]
        assert Enum.all?(pages, &(length(&1["approvals"]) <= 32))
        found = pages |> Enum.flat_map(& &1["approvals"]) |> ids("approval_id")
        assert found == Enum.uniq(found)
        assert Enum.map(plans, & &1.approval_id) -- found == []
        refute late.approval_id in found

        if name == "operator" do
          executions = Enum.flat_map(pages, & &1["executions"])
          assert ids(receipts) -- ids(executions) == []
        end

        # The feed continues where the snapshot was taken.
        feed = events(key, name, "/activity?after=#{first["sequence"]}")
        pending = for {"approval", e} <- feed, do: e["approval_id"]
        assert pending == [late.approval_id]
      end
    end

    test "shows an operator a request that was decided meanwhile, and the feed ends it",
         %{key: key} do
      plans = for _ <- 1..40, do: propose()
      last = List.last(plans)
      [one, two] = pages(key, "operator", fn 1 -> decide(last, :approve) end)

      assert ids(one["approvals"] ++ two["approvals"], "approval_id") ==
               Enum.map(plans, & &1.approval_id)

      assert %{"status" => "pending"} = List.last(two["approvals"])

      assert [{"approval", %{"approval_id" => id, "status" => "approved"}}] =
               events(key, "operator", "/activity?after=#{one["sequence"]}")

      assert id == last.approval_id
      # The approver can no longer decide it, so a later page leaves it out.
      [_, two] = pages(key, "reviewer", fn 1 -> decide(Enum.at(plans, 38), :deny) end)
      assert length(two["approvals"]) == 6
    end

    test "leaves out requests that have expired", %{key: key} do
      Application.put_env(:exos, :approval_ttl_ms, 500)
      propose()
      Process.sleep(550)
      Application.put_env(:exos, :approval_ttl_ms, 5_000)
      plan = propose()
      assert [%{"approvals" => [%{"approval_id" => id}]}] = pages(key, "operator")
      assert id == plan.approval_id

      # The journal's clock is ahead, so the decision records the expiry.
      {:ok, _} = Journal.append(%{kind: "unrelated"}, now: now() + 6_000)
      reviewer = %{gateway: "macus", principal: "reviewer", target: host_id()}
      reviewer = Map.put(reviewer, :scopes, ["approvals.decide"])
      assert {:error, :approval_required} = Approvals.decide(reviewer, plan, :approve)
      assert [%{"approvals" => []}] = pages(key, "operator")
      assert {"approval", last} = List.last(events(key, "operator", "/activity"))
      assert %{"approval_id" => ^id, "status" => "expired"} = last
    end

    test "shows each execution as it was at the snapshot", %{key: key} do
      open = for _ <- 1..40, do: submit(key, "owner", @open)
      by_id = Map.new(open, &{&1["execution_id"], &1})

      # Move every one on, those already sent and those still to come.
      between = fn 1 -> Enum.each(open, &deny/1) end
      assert [one, two] = pages(key, "owner", between)
      rows = one["executions"] ++ two["executions"]
      assert length(rows) == 40
      for row <- rows, do: assert(row == by_id[row["execution_id"]])
      assert Enum.all?(rows, &(&1["stage"] == "recorded"))

      denied = events(key, "owner", "/activity?after=#{one["sequence"]}")
      assert length(denied) == 40
      assert Enum.all?(denied, fn {"execution", e} -> e["stage"] == "denied" end)
    end

    test "has every unresolved execution and a bounded number of finished ones", %{key: key} do
      open = submit(key, "owner", @open)
      finished = for _ <- 1..70, do: submit(key)
      rows = key |> pages("owner") |> Enum.flat_map(& &1["executions"])
      assert hd(rows) == open
      recent = finished |> Enum.reverse() |> Enum.take(64) |> ids()
      assert ids(tl(rows)) == recent
    end

    test "counts an indeterminate execution as unresolved", %{key: key} do
      %{"execution_id" => id} = open = submit(key, "owner", @open)
      e = Repo.get!(Execution, id)
      attrs = %{gateway: e.gateway, principal: e.principal, target: e.target}
      ids = %{"execution_id" => id, "step_id" => e.step_id}
      operation = %{"operation_id" => @open, "contract_version" => "1"}
      intent = Map.merge(attrs, %{kind: "capability_intent", metadata: Map.merge(ids, operation)})
      append = fn attrs -> Writer.run(fn -> Audit.append_and_project(attrs, now()) end) end
      {:ok, %{sequence: sequence}} = append.(intent)
      outcome = Map.merge(ids, %{"intent_sequence" => sequence, "code" => "indeterminate"})
      {:ok, _} = append.(Map.merge(attrs, %{kind: "capability_outcome", metadata: outcome}))

      submit(key)
      assert [%{"executions" => [first, _]}] = pages(key, "owner")
      assert first["stage"] == "indeterminate"
      assert first["execution_id"] == open["execution_id"]
    end
  end

  describe "a continuation" do
    setup %{key: key} do
      receipts = for _ <- 1..40, do: submit(key, "owner", @open)
      page = key |> read("owner", "/executions") |> ok()
      assert is_binary(page["next"])
      {:ok, next: "/executions?next=" <> page["next"], page: page, receipts: receipts}
    end

    test "can be repeated after a lost response", %{key: key, next: next} do
      page = key |> read("owner", next) |> ok()
      assert length(page["executions"]) == 8
      assert key |> read("owner", next) |> ok() == page
    end

    test "expires, also with the boot", %{key: key, next: next} do
      Application.put_env(:exos, :snapshot_ttl_ms, 0)
      refused(read(key, "owner", next), 410, "snapshot_expired")
      Application.delete_env(:exos, :snapshot_ttl_ms)
      assert ok(read(key, "owner", next))
      Snapshot.create_key()
      error = refused(read(key, "owner", next), 410, "snapshot_expired")
      assert error["retryable"] == false
    end

    test "does not start a new term with each page", %{key: key} do
      for _ <- 1..40, do: submit(key, "owner", @open)
      first = key |> read("owner", "/executions") |> ok()
      begun = System.monotonic_time(:millisecond)
      Process.sleep(1_000)
      second = key |> read("owner", "/executions?next=" <> first["next"]) |> ok()
      third = "/executions?next=" <> second["next"]

      # The first page is at least this old, however slow this test is. The second is not,
      # so a term that began with it would still run.
      Application.put_env(:exos, :snapshot_ttl_ms, System.monotonic_time(:millisecond) - begun)
      refused(read(key, "owner", third), 410, "snapshot_expired")
      Application.delete_env(:exos, :snapshot_ttl_ms)
      assert ok(read(key, "owner", third))
    end

    test "serves only the caller and target it was made for", context do
      %{key: key, public: public, next: next} = context
      refused(read(key, "other", next), 410, "snapshot_expired")

      :ok = Keys.put(%{seed(public) | targets: [host_id(), "exos-vz-2"]})
      all = Application.fetch_env!(:exos, Executions)
      own = Map.fetch!(all, actor("owner"))
      grants(Executions, Map.put(all, actor("owner", "exos-vz-2"), own))
      other = %{"target" => "exos-vz-2"}
      refused(read(key, "owner", next, other), 410, "snapshot_expired")
      assert ok(read(key, "owner", next))
    end

    test "that was altered or never issued is refused", %{key: key, next: next} do
      for path <- [next <> "x", "/executions?next=abc"],
          do: refused(read(key, "owner", path), 410, "snapshot_expired")

      long = String.duplicate("a", 5_000)

      for query <- ["next=", "after=1", "next=" <> long],
          do: refused(read(key, "owner", "/executions?" <> query), 400, "invalid_cursor")
    end

    test "ends when a cut removes entries between pages", context do
      %{key: key, next: next, receipts: receipts, page: page} = context
      through = Enum.map(receipts, &deny/1) |> List.last()
      cut(key, through)
      refused(read(key, "owner", next), 410, "snapshot_expired")

      # Its sequence is now below the cut, so the feed cannot continue from it either.
      conn = read(key, "owner", "/activity?after=#{page["sequence"]}")
      assert refused(conn, 410, "activity_gap")["pruned_through"] == through
    end

    test "ends when all access is withdrawn", %{key: key, next: next} do
      # The caller's own executions are of a provider's operation and need only the scope.
      grants(Executions, %{})
      refused(read(key, "owner", next), 410, "snapshot_expired")
      refused(read(key, "owner", next, %{"scopes" => []}), 403, "execution_forbidden")
    end

    test "ends when the operator grant is withdrawn, and a new one shows less", %{key: key} do
      theirs = submit(key, "other", @open)
      both = %{"scopes" => ["executions.read", "journal.read"]}
      audit = %{actor("other") => ["journal.read"]}
      grants(Audit, audit)
      page = key |> read("other", "/executions", both) |> ok()
      next = "/executions?next=" <> page["next"]
      assert ok(read(key, "other", next, both))

      grants(Audit, %{})
      refused(read(key, "other", next, both), 410, "snapshot_expired")
      page = key |> read("other", "/executions", both) |> ok()
      assert ids(page["executions"]) == [theirs["execution_id"]]

      # A grant that comes back does not matter. A continuation needs the same rights.
      grants(Audit, audit)
      assert ok(read(key, "other", next, both))
    end

    test "ends when an approver loses an assignment", %{key: key} do
      for _ <- 1..33, do: propose()
      page = key |> read("reviewer", "/executions") |> ok()
      next = "/executions?next=" <> page["next"]
      assigned = Application.fetch_env!(:exos, Approvals)
      beta = [%{permissions: ["approvals.decide"], resources: %{"profile" => "beta"}}]
      grants(Approvals, Map.new(assigned, fn {k, _} -> {k, beta} end))
      refused(read(key, "reviewer", next), 410, "snapshot_expired")
      page = key |> read("reviewer", "/executions") |> ok()
      assert page["approvals"] == []
      assert events(key, "reviewer", "/activity?after=#{page["sequence"] - 2}") == []
      grants(Approvals, assigned)
      assert ok(read(key, "reviewer", next))["approvals"] |> length() == 1
    end
  end

  test "an expired cursor is recovered through the snapshot without new work", %{key: key} do
    %{"journal_sequence" => through} = submit(key)
    kept = submit(key)
    pending = submit(key, "owner", @open)
    plan = propose()
    cut(key, through)
    refusals = count("refusal")

    conn = read(key, "operator", "/activity?after=0")

    assert refused(conn, 410, "activity_gap") == %{
             "code" => "activity_gap",
             "message" => "entries after the cursor were removed",
             "retryable" => false,
             "pruned_through" => through
           }

    assert count("refusal") == refusals + 1
    before = {count("execution_recorded"), count("capability_intent")}

    [page] = pages(key, "operator")
    assert page["executions"] == [pending, Map.delete(kept, "result")]
    assert ids(page["approvals"], "approval_id") == [plan.approval_id]

    # What commits before the gateway continues arrives exactly once.
    last = deny(pending)
    decide(plan, :approve)

    assert [{"execution", moved}, {"approval", %{"status" => "approved"}}] =
             events(key, "operator", "/activity?after=#{page["sequence"]}")

    id = pending["execution_id"]
    assert moved == %{"execution_id" => id, "sequence" => last, "stage" => "denied"}
    assert key |> read("operator", "/executions/#{id}") |> ok() |> Map.get("stage") == "denied"
    assert {count("execution_recorded"), count("capability_intent")} == before

    # The cut itself is a valid cursor.
    assert [_ | _] = events(key, "operator", "/activity?after=#{through}")
  end

  test "one execution replays completely from below a cut or is unknown", %{key: key} do
    %{"journal_sequence" => through, "execution_id" => removed} = submit(key)
    %{"execution_id" => kept} = submit(key)
    cut(key, through)

    for cursor <- [0, through - 1, through] do
      stages =
        for {_, e} <- events(key, "owner", "/executions/#{kept}/events?after=#{cursor}"),
            do: e["stage"]

      assert stages == ~w(recorded running succeeded)
    end

    refused(read(key, "owner", "/executions/#{removed}/events"), 404, "execution_not_found")
  end

  test "a gap needs read access first", %{key: key} do
    %{"journal_sequence" => through} = submit(key)
    cut(key, through)
    grants(Executions, %{})
    error = refused(read(key, "owner", "/activity?after=0"), 403, "execution_forbidden")
    refute Map.has_key?(error, "pruned_through")
  end

  test "targets are isolated, whoever reads", %{key: key, public: public} do
    :ok = Keys.put(%{seed(public) | targets: [host_id(), "exos-vz-2"]})
    all = Application.fetch_env!(:exos, Executions)
    own = Map.fetch!(all, actor("owner"))
    grants(Executions, Map.put(all, actor("owner", "exos-vz-2"), own))

    grants(Audit, %{
      actor("operator") => ["journal.read"],
      actor("operator", "exos-vz-2") => ["journal.read"]
    })

    here = submit(key, "owner", @open)["execution_id"]
    there = submit(key, "owner", @open, "exos-vz-2")["execution_id"]

    for name <- ["owner", "operator"],
        {target, mine, foreign} <- [
          {host_id(), here, there},
          {"exos-vz-2", there, here}
        ] do
      on = %{"target" => target}

      assert key |> read(name, "/executions", on) |> ok() |> Map.get("executions") |> ids() == [
               mine
             ]

      feed = key |> read(name, "/activity", on) |> ok()
      assert for(%{"payload" => e} <- feed["events"], do: e["execution_id"]) == [mine]

      for path <- ["", "/events"],
          do:
            refused(
              read(key, name, "/executions/#{foreign}#{path}", on),
              404,
              "execution_not_found"
            )
    end
  end

  test "another API version or an enrollment generation is refused", %{key: key} do
    %{"execution_id" => id} = submit(key)

    for path <- @routes ++ ["/executions/#{id}/events"],
        overrides <- [%{"api_version" => "2"}, %{"generation" => 3}],
        name <- ["owner", "operator", "reviewer"] do
      refused(read(key, name, path, overrides), 400, "unsupported_execution_api")
    end
  end

  test "a malformed cursor is refused", %{key: key} do
    for query <- ["after=-1", "after=01", "after=x", "after=", "after=1&a=1", "before=1"] do
      refused(read(key, "owner", "/activity?" <> query), 400, "invalid_cursor")
    end
  end

  test "nothing is returned after the signed deadline, however long the read took", %{key: key} do
    submit(key)
    parent = self()

    slow = fn _, _, %{source: source}, _ ->
      if source == "journal_cuts" and self() == parent, do: Process.sleep(450)
    end

    :ok = :telemetry.attach("slow", [:ex_os, :repo, :query], slow, nil)
    on_exit(fn -> :telemetry.detach("slow") end)

    for path <- @routes do
      conn = read(key, "owner", path, %{"deadline" => now() + 400})
      refused(conn, 401, "assertion_expired")
    end
  end

  test "a journal that cannot be read gives a retryable refusal", %{key: key} do
    submit(key)
    Repo.query!("DROP TRIGGER journal_entries_no_update")
    Repo.query!("UPDATE journal_entries SET recorded_at = 1 WHERE kind = 'execution_recorded'")

    for path <- @routes do
      error = refused(read(key, "owner", path), 503, "journal_unavailable")
      assert error["retryable"]
    end
  end
end
