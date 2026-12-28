defmodule ExOS.Web.JournalControllerTest do
  @moduledoc "Who can read which entry and whose sealed content, over the signed gateway API."
  use ExOS.ConnCase

  import ExOS.JournalFixtures
  import ExUnit.CaptureLog

  alias ExOS.{Admission, CanonicalJSON, Dispatcher, Executions, Journal, Repo, SealReader}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approval, Approvals, Audit, Registry}
  alias ExOS.Executions.{Events, Execution}
  alias ExOS.Gateway.Keys
  alias ExOS.GatewayReadFixture, as: Read
  alias ExOS.Journal.{Checkpoint, Content, Entry}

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
    def execute(_, _), do: {:ok, %{"value" => "removed-secret"}}
  end

  @remove {"fixture.remove", "1", %{"profile" => "alpha"}}
  @submitter ["executions.mutate" | Read.scopes()]
  @operator ["journal.content.read", "journal.read"]

  setup do
    previous = for k <- [Audit, Approvals], do: {k, Application.fetch_env(:exos, k)}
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

    Application.put_env(:exos, Audit, %{actor("operator") => @operator})
    grants = Application.fetch_env!(:exos, Dispatcher)

    own = %{read_own: true, submit: [{"fixture.read", "1", Read.input()}, @remove]}
    Application.put_env(:exos, Executions, %{actor("owner") => own, actor("other") => own})

    Application.put_env(
      :exos,
      Dispatcher,
      for name <- ["owner", "other"],
          operation <- ["fixture.read", "fixture.remove"],
          resources <- [%{"profile" => "alpha"}, %{"profile" => "beta"}],
          reduce: grants do
        all ->
          key = Tuple.insert_at(actor(name), 3, operation) |> Tuple.insert_at(4, "1")
          grant = %{permissions: ["fixture.read"], resources: resources}
          Map.update(all, key, [grant], &Enum.uniq([grant | &1]))
      end
    )

    {:ok, key: key}
  end

  defp actor(name), do: {"macus", name, host_id()}

  defp request(key, name, scopes, method, path, bytes \\ "", overrides \\ %{}) do
    headers = if method == "POST", do: [{"content-type", "application/json"}], else: []
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    signed =
      %{
        "host" => "macus.internal",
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

    conn = Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
    if method == "POST", do: post(conn, path, bytes), else: get(conn, path)
  end

  defp read(key, name, scopes, path), do: request(key, name, scopes, "GET", path)
  defp content(key, name, scopes, n), do: read(key, name, scopes, "/journal/#{n}/content")

  defp submit(key, operation \\ "fixture.read", dispatch \\ "dispatch") do
    step = %{
      "step_id" => "step",
      "operation_id" => operation,
      "contract_version" => "1",
      "input" => Read.input()
    }

    bytes = Jason.encode!(%{"dispatch_id" => dispatch, "nonce" => nonce(), "steps" => [step]})
    receipt = json_response(request(key, "owner", @submitter, "POST", "/executions", bytes), 202)
    {receipt, bytes}
  end

  defp open(%{"content" => %{"id" => id}, "sealed" => sealed}) do
    {_, private} = reader()
    {:ok, SealReader.open(private, Content.context(host_id(), id), sealed)}
  end

  defp preview(name \\ "owner", profile \\ "alpha") do
    caller = %{gateway: "macus", principal: name, target: host_id(), scopes: ["fixture.read"]}
    input = %{"profile" => profile}
    {:ok, %{result: plan}} = Dispatcher.dry_run(caller, "fixture.remove", "1", input)
    {plan, Repo.get!(Approval, plan.approval_id).request_sequence}
  end

  defp approver(resources) do
    key = Tuple.insert_at(actor("reviewer"), 3, "fixture.remove") |> Tuple.insert_at(4, "1")
    grants = [%{permissions: ["approvals.decide"], resources: resources}]
    Application.put_env(:exos, Approvals, %{key => grants})
    %{gateway: "macus", principal: "reviewer", target: host_id(), scopes: ["approvals.decide"]}
  end

  defp entries(key, name, scopes) do
    json_response(read(key, name, scopes, "/journal"), 200)["entries"]
  end

  describe "a submitter" do
    test "reads the sealed request and result of their own execution", %{key: key} do
      {receipt, bytes} = submit(key)
      kinds = for e <- entries(key, "owner", @submitter), into: %{}, do: {e["kind"], e}
      request = kinds["request"]
      result = kinds["capability_outcome"]
      assert result["sequence"] == receipt["journal_sequence"]

      for {entry, plaintext} <- [
            {request, bytes},
            {result, CanonicalJSON.encode!(%{"value" => "private-result"})}
          ] do
        conn = content(key, "owner", ["executions.read"], entry["sequence"])
        assert get_resp_header(conn, "cache-control") == ["no-store"]
        body = json_response(conn, 200)
        assert body |> Map.keys() |> Enum.sort() == ~w(content content_sha256 sealed sequence)
        assert body["content"] == entry["metadata"]["content"]
        assert body["content_sha256"] == entry["content_sha256"]
        digest = :crypto.hash(:sha256, body["sealed"]) |> Base.encode16(case: :lower)
        assert body["content_sha256"] == digest
        assert open(body) == {:ok, plaintext}
      end

      # Reading leaves its own trace, like any other request.
      path = "/journal/#{result["sequence"]}/content"
      assert Enum.any?(documents(), &(&1["metadata"]["path"] == path))
    end

    test "reads output that their execution streamed, and nobody else does", %{key: key} do
      {receipt, _} = submit(key)
      {:ok, sealed} = Content.seal("streamed output")

      {:ok, entry} =
        Journal.append(%{
          kind: "execution_output",
          gateway: "macus",
          principal: "owner",
          target: host_id(),
          metadata: %{"execution_id" => receipt["execution_id"], "ordinal" => 1},
          content: sealed
        })

      response = content(key, "owner", ["executions.read"], entry.sequence)
      assert open(json_response(response, 200)) == {:ok, "streamed output"}
      assert json_response(content(key, "other", @submitter, entry.sequence), 404)
    end

    test "reads the result of an approved mutation", %{key: key} do
      reviewer = approver(Read.input())
      {plan, _} = preview()
      {:ok, :approve} = Approvals.decide(reviewer, plan, :approve)
      grants = Application.fetch_env!(:exos, Executions)
      bound = put_in(grants, [actor("owner"), :approved], %{"mutate" => plan.approval_id})
      Application.put_env(:exos, Executions, bound)
      {receipt, _} = submit(key, "fixture.remove", "mutate")

      response = content(key, "owner", ["executions.read"], receipt["journal_sequence"])
      assert open(json_response(response, 200)) == {:ok, ~s({"value":"removed-secret"})}
      refute response.resp_body =~ plan.approval_id
    end

    test "loses access with their read grant", %{key: key} do
      {receipt, _} = submit(key)
      sequence = receipt["journal_sequence"]
      assert json_response(content(key, "owner", ["executions.submit"], sequence), 403)
      Application.put_env(:exos, Executions, %{})
      response = content(key, "owner", ["executions.read"], sequence)
      assert json_response(response, 403)["error"]["code"] == "journal_forbidden"

      # Being an approver as well does not bring it back.
      key5 = Tuple.insert_at(actor("owner"), 3, "fixture.remove") |> Tuple.insert_at(4, "1")
      grants = [%{permissions: ["approvals.decide"], resources: Read.input()}]
      Application.put_env(:exos, Approvals, %{key5 => grants})
      scopes = ["approvals.decide", "executions.read"]
      assert json_response(content(key, "owner", scopes, sequence), 404)
      assert entries(key, "owner", scopes) == []
    end
  end

  test "an agent never reads another agent's content, whatever it claims", %{key: key} do
    {_, _} = submit(key)
    preview()
    last = Repo.aggregate(Entry, :max, :sequence)
    sealed = Repo.all(Content)
    assert length(sealed) == 3
    scopes = Enum.uniq(@submitter ++ @operator ++ ["approvals.decide"])
    missing = json_response(content(key, "other", scopes, 999_999), 404)

    check = fn ->
      for sequence <- 1..last do
        response = content(key, "other", scopes, sequence)
        # The same answer as for an entry that does not exist.
        assert json_response(response, 404) == missing
        for item <- sealed, do: refute(response.resp_body =~ item.sealed)
      end

      assert Enum.all?(entries(key, "other", scopes), &(&1["principal"] == "other"))
    end

    check.()

    # A content grant without an operator grant reveals nothing more.
    grants = Application.fetch_env!(:exos, Audit)
    Application.put_env(:exos, Audit, Map.put(grants, actor("other"), ["journal.content.read"]))
    check.()
  end

  describe "an operator" do
    test "needs the content grant and its scope besides the read grant", %{key: key} do
      {receipt, _} = submit(key)
      sequence = receipt["journal_sequence"]
      result = content(key, "operator", @operator, sequence)
      assert {:ok, ~s({"value":"private-result"})} = open(json_response(result, 200))

      refuse = fn scopes ->
        response = content(key, "operator", scopes, sequence)
        assert json_response(response, 403)["error"]["code"] == "journal_content_forbidden"
        refute response.resp_body =~ "exos-seal"
      end

      refuse.(["journal.read"])
      Application.put_env(:exos, Audit, %{actor("operator") => ["journal.read"]})
      refuse.(@operator)
      assert Enum.any?(entries(key, "operator", @operator), &(&1["sequence"] == sequence))

      Application.put_env(:exos, Audit, %{actor("operator") => ["journal.content.read"]})
      assert json_response(content(key, "operator", @operator, sequence), 403)
    end

    test "gets a distinct answer once content is removed", %{key: key} do
      {receipt, _} = submit(key)
      drop_contents()
      response = content(key, "operator", @operator, receipt["journal_sequence"])
      assert json_response(response, 410)["error"]["code"] == "journal_content_removed"
      # The first entry is an admission, which never had content.
      assert json_response(content(key, "operator", @operator, 1), 404)
    end

    test "never receives bytes that the chain does not cover", %{key: key} do
      {receipt, _} = submit(key)
      Repo.query!("DROP TRIGGER journal_contents_no_update")
      Repo.query!("UPDATE journal_contents SET sealed = 'exos-seal/1.forged'")
      response = content(key, "operator", @operator, receipt["journal_sequence"])
      assert json_response(response, 503)["error"]["code"] == "journal_unavailable"
      refute response.resp_body =~ "forged"
    end

    test "never receives content under an altered entry", %{key: key} do
      {receipt, _} = submit(key)
      sequence = receipt["journal_sequence"]
      Repo.query!("DROP TRIGGER journal_entries_no_update")
      Repo.query!("UPDATE journal_entries SET principal = 'other' WHERE sequence = ?", [sequence])
      response = content(key, "operator", @operator, sequence)
      assert json_response(response, 503)["error"]["code"] == "journal_unavailable"
      refute response.resp_body =~ "exos-seal"
    end

    test "cannot reach another target, and sees host entries that name none", %{key: key} do
      {public, signer} = keypair()
      {:ok, sealed} = Content.seal("elsewhere")
      {:ok, elsewhere} = Journal.append(%{kind: "request", target: "other", content: sealed})
      assert json_response(content(key, "operator", @operator, elsewhere.sequence), 404)
      refute Enum.any?(entries(key, "operator", @operator), &(&1["target"] == "other"))

      # A local call without a valid identity is denied without a target.
      {:ok, before} = Checkpoint.issue(host_id(), signer)
      {:error, _} = Dispatcher.dispatch(%{}, "fixture.read", "1", %{})
      assert Repo.get_by!(Entry, kind: "capability_denied").target == nil
      {:ok, next} = Checkpoint.issue(host_id(), signer)

      path = "/journal?after=#{before["sequence"]}"
      %{"entries" => rows} = json_response(read(key, "operator", @operator, path), 200)
      proof = Enum.take_while(rows, &(&1["sequence"] <= next["sequence"]))
      assert :ok = Checkpoint.advance(host_id(), public, before, next, proof)
      refute Enum.any?(entries(key, "owner", @submitter), &is_nil(&1["target"]))
    end

    test "is told when entries before the cursor were removed", %{key: key} do
      submit(key)
      drop_contents()
      expire_claims()
      last = Repo.one!(Execution).journal_sequence
      cut!(host_id(), keypair(), key, last)
      page = json_response(read(key, "operator", @operator, "/journal?after=0"), 200)
      assert page["pruned_through"] == last
      assert hd(page["entries"])["sequence"] == last + 1
      page = json_response(read(key, "operator", @operator, "/journal?after=#{last}"), 200)
      refute Map.has_key?(page, "pruned_through")
      assert json_response(content(key, "operator", @operator, last), 404)
    end
  end

  describe "an assigned approver" do
    @scopes ["approvals.decide"]

    test "sees only the open request they can decide", %{key: key} do
      reviewer = approver(%{"profile" => "alpha"})
      submit(key)
      {plan, sequence} = preview()
      preview("owner", "beta")

      assert [entry] = entries(key, "reviewer", @scopes)
      assert %{"sequence" => ^sequence, "kind" => "approval_requested"} = entry
      assert %{"plan_sha256" => _, "expires_at" => _} = entry["metadata"]
      refute inspect(entry) =~ "alpha"

      # The preview is content, so it needs the content grant as well.
      wide = @scopes ++ ["journal.content.read"]
      assert json_response(content(key, "reviewer", wide, sequence), 403)
      grants = Application.fetch_env!(:exos, Audit)

      Application.put_env(
        :exos,
        Audit,
        Map.put(grants, actor("reviewer"), ["journal.content.read"])
      )

      assert {:ok, bytes} = open(json_response(content(key, "reviewer", wide, sequence), 200))
      assert Jason.decode!(bytes)["approval_id"] == plan.approval_id

      for other <- Enum.to_list(1..Repo.aggregate(Entry, :max, :sequence)) -- [sequence] do
        assert json_response(content(key, "reviewer", wide, other), 404)
      end

      assert json_response(read(key, "reviewer", ["executions.read"], "/journal"), 403)

      # The same resources without the permission to decide are not an assignment.
      assigned = Application.fetch_env!(:exos, Approvals)
      viewer = [%{permissions: ["fixture.read"], resources: Read.input()}]
      Application.put_env(:exos, Approvals, Map.new(assigned, fn {k, _} -> {k, viewer} end))
      assert entries(key, "reviewer", @scopes) == []
      Application.put_env(:exos, Approvals, assigned)
      {:ok, :deny} = Approvals.decide(reviewer, plan, :deny)
      assert entries(key, "reviewer", @scopes) == []
      assert json_response(content(key, "reviewer", wide, sequence), 404)
    end

    test "sees nothing once it expired, lapsed or was their own", %{key: key} do
      approver(%{"profile" => "alpha"})
      previous = Application.fetch_env(:exos, :approval_ttl_ms)
      Application.put_env(:exos, :approval_ttl_ms, 1_000)

      on_exit(fn ->
        case previous do
          {:ok, ttl} -> Application.put_env(:exos, :approval_ttl_ms, ttl)
          :error -> Application.delete_env(:exos, :approval_ttl_ms)
        end
      end)

      # Long enough for a slow machine to record the request before it expires.
      {plan, _} = preview()
      assert [_] = entries(key, "reviewer", @scopes)
      Process.sleep(max(plan.expires_at - System.os_time(:millisecond) + 1, 0))
      assert entries(key, "reviewer", @scopes) == []

      # A restart replaces the key that open requests are bound to.
      Application.put_env(:exos, :approval_ttl_ms, 60_000)
      preview()
      assert [_] = entries(key, "reviewer", @scopes)
      Approvals.create_plan_key()
      assert entries(key, "reviewer", @scopes) == []

      grants = Application.fetch_env!(:exos, Dispatcher)
      owner = Tuple.insert_at(actor("owner"), 3, "fixture.remove") |> Tuple.insert_at(4, "1")
      mine = Tuple.insert_at(actor("reviewer"), 3, "fixture.remove") |> Tuple.insert_at(4, "1")
      Application.put_env(:exos, Dispatcher, Map.put(grants, mine, grants[owner]))
      preview("reviewer")
      assert entries(key, "reviewer", @scopes) == []
    end
  end

  test "malformed content requests are refused", %{key: key} do
    for path <-
          ~w(/journal/01/content /journal/x/content /journal/-1/content /journal/1/content?a=1) do
      assert json_response(read(key, "operator", @operator, path), 400)
    end

    path = "/journal/1/content"
    version = request(key, "operator", @operator, "GET", path, "", %{"api_version" => "2"})
    assert json_response(version, 400)
    assert json_response(read(key, "stranger", @operator, path), 403)
  end

  test "content stays out of feed events, logs and database telemetry", %{key: key} do
    parent = self()
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    events = [[:ex_os, :repo, :query], [:exos, :package, :activation, :stop]]
    collect = fn event, measured, metadata, _ -> send(parent, {event, {measured, metadata}}) end
    :telemetry.attach_many(__MODULE__, events, collect, nil)
    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    log =
      capture_log(fn ->
        Logger.configure(level: :debug)
        {receipt, _} = submit(key)
        n = receipt["journal_sequence"]
        assert open(json_response(content(key, "owner", @submitter, n), 200))
        assert json_response(content(key, "other", @submitter, n), 404)
        send(parent, {:execution, receipt["execution_id"]})
        Logger.configure(level: level)
      end)

    assert_received {:execution, id}
    assert log =~ "journal_entries"
    a = %{gateway: "macus", principal: "owner", target: host_id(), scopes: ["executions.read"]}
    a = Map.merge(a, %{api_version: "1", generation: nil})

    for topic <- ["activity:" <> host_id(), "executions:" <> id] do
      assert {:ok, %{events: [_ | _] = feed}} = Events.page(a, topic, 0)

      for {"execution", event} <- feed,
          do: assert(Enum.sort(Map.keys(event)) == [:execution_id, :sequence, :stage])
    end

    recorded = drain([])
    assert length(recorded) > 10

    for text <- [log | recorded], secret <- ["private-result", ~s("profile"), "alpha"] do
      refute text =~ secret
    end

    # Phoenix events carry the connection. Nothing but its own logger, which logs
    # neither bodies nor parameters here, may receive them.
    for %{event_name: [:phoenix | _], id: handler} <- :telemetry.list_handlers([]) do
      assert match?({Phoenix.Logger, _}, handler)
    end
  end

  defp drain(all) do
    receive do
      {[root | _], data} when root in [:exos, :ex_os] ->
        drain([inspect(data, limit: :infinity, printable_limit: :infinity) | all])
    after
      0 -> all
    end
  end
end
