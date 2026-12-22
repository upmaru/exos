defmodule ExOS.Journal.EntryContentTest do
  @moduledoc "What each journaled action and response keeps, and that all of it is sealed."
  use ExOS.ConnCase

  import ExOS.DataCase, only: [queue_dispatch: 2, wait_for_intent: 3]
  import ExUnit.CaptureLog

  alias ExOS.{Admission, CanonicalJSON, Dispatcher, Executions, Journal, Repo, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approval, Approvals, Audit, Budget, Registry}
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Content, Entry, Projection, Replay, Writer}
  alias ExOS.SealReader

  @secret "hunter2-in-the-input"
  @line String.duplicate("private output. ", 256)

  defmodule Command do
    @moduledoc "Stands in for a command: ten 4 KiB blocks of output and an exit status."
    @behaviour ExOS.Capability

    alias ExOS.Journal.EntryContentTest

    @impl true
    def descriptor do
      text = %{"type" => "string", "maxLength" => 4096}
      output = Map.new(0..9, &{"output_#{&1}", text})

      %{
        operation_id: "fixture.command",
        contract_version: "1",
        description: "Run a command in the selected profile.",
        permissions: ["fixture.command"],
        resource_fields: ["profile"],
        input_schema: object(%{"profile" => text, "stdin" => text}),
        result_schema: object(Map.put(output, "exit_status", %{"type" => "integer"})),
        effects: Application.get_env(:exos, __MODULE__, :read_only),
        idempotent: not destructive?(),
        failure_codes: [:not_found],
        approval: if(destructive?(), do: :required, else: :none),
        rollback: if(destructive?(), do: :unsupported, else: :not_applicable)
      }
    end

    defp destructive?, do: Application.get_env(:exos, __MODULE__) == :destructive

    defp object(properties) do
      %{
        "type" => "object",
        "properties" => properties,
        "required" => Map.keys(properties),
        "additionalProperties" => false
      }
    end

    @impl true
    def execute(_context, _input) do
      send(EntryContentTest, {:called, self()})

      if hook = Application.get_env(:exos, :entry_content_hook), do: hook.()
      {:ok, EntryContentTest.result()}
    end
  end

  def result, do: 0..9 |> Map.new(&{"output_#{&1}", @line}) |> Map.put("exit_status", 1)

  @input %{"profile" => "alpha", "stdin" => @secret}
  @scopes ["executions.read", "executions.submit", "fixture.command"]

  setup do
    Process.register(self(), __MODULE__)
    {public, key} = keypair()
    :ok = Keys.put(seed(public))
    host = host_id()
    keys = [Dispatcher, Executions, Approvals, Audit, Command, :entry_content_hook]
    previous = for k <- keys, do: {k, Application.fetch_env(:exos, k)}

    on_exit(fn ->
      Keys.put({:error, :no_seed})
      Registry.withdraw("fixture.command")

      for {k, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:exos, k, v)
          :error -> Application.delete_env(:exos, k)
        end
      end
    end)

    resources = %{"profile" => "alpha"}

    Application.put_env(:exos, Dispatcher, %{
      {"macus", "owner", host, "fixture.command", "1"} => [
        %{permissions: ["fixture.command"], resources: resources}
      ]
    })

    Application.put_env(:exos, Approvals, %{
      {"macus", "reviewer", host, "fixture.command", "1"} => [
        %{permissions: ["approvals.decide"], resources: resources}
      ]
    })

    Application.put_env(:exos, Executions, %{
      {"macus", "owner", host} => %{
        read_own: true,
        submit: [{"fixture.command", "1", @input}]
      }
    })

    :ok = Registry.register(Command)

    caller = %{gateway: "macus", principal: "owner", target: host, scopes: ["fixture.command"]}
    {:ok, key: key, public: public, caller: caller}
  end

  describe "a gateway submission" do
    test "keeps the exact signed request and the full output, sealed", %{key: key} do
      bytes = Jason.encode!(submission())
      receipt = json_response(post_body(key, "/executions", bytes), 202)
      assert receipt["result"] == result()
      id = receipt["execution_id"]

      request = entry("request")
      assert open_content(request) == bytes
      assert %{"execution_id" => ^id, "step_id" => "run"} = Journal.metadata(request)

      # The reader can check the sealed request against what the gateway signed.
      digest = Base.encode16(:crypto.hash(:sha256, open_content(request)), case: :lower)
      assert Journal.metadata(entry("execution_recorded"))["request_sha256"] == digest
      assert Journal.metadata(entry("routed_request"))["body"]["sha256"] == digest

      outcome = entry("capability_outcome")
      assert Jason.decode!(open_content(outcome)) == result()
      assert Journal.metadata(outcome)["content"]["length"] > 40_960
      assert Journal.metadata(outcome)["execution_id"] == id

      refute entry("capability_intent").content_sha256
      assert_no_content_outside_envelopes()
      assert {:ok, _} = Replay.rebuild()
    end

    test "is refused before any receipt without a reader key, then accepted unchanged", %{
      key: key,
      public: public
    } do
      :ok = Keys.put(seed_without_reader(public))
      bytes = Jason.encode!(submission())
      conn = post_body(key, "/executions", bytes)

      assert %{"error" => %{"code" => "reader_key_unavailable", "retryable" => true}} =
               json_response(conn, 503)

      refute_received {:called, _}
      assert Repo.aggregate(Execution, :count) == 0
      assert kinds() == ["routed_request", "refusal"]
      assert Journal.metadata(entry("refusal"))["code"] == "reader_key_unavailable"

      :ok = Keys.put(seed(public))
      receipt = json_response(post_body(key, "/executions", bytes), 202)
      assert receipt["stage"] == "succeeded"

      # Recovery needs no content, so it works without the key.
      :ok = Keys.put(seed_without_reader(public))
      again = json_response(post_body(key, "/executions", bytes), 202)
      assert again == Map.delete(receipt, "result")
    end

    test "needs a nonce that keeps its signed digest from confirming a guess", %{key: key} do
      for nonce <- [nil, "", "short", 42, String.duplicate("a", 129), String.duplicate("=", 22)] do
        body = Map.put(submission(), "nonce", nonce)

        assert %{"error" => %{"code" => "invalid_submission"}} =
                 json_response(post_body(key, "/executions", Jason.encode!(body)), 400)
      end

      bytes = submission() |> Map.delete("nonce") |> Jason.encode!()

      assert %{"error" => %{"code" => "invalid_submission"}} =
               json_response(post_body(key, "/executions", bytes), 400)

      assert Repo.aggregate(Execution, :count) == 0
      refute_received {:called, _}
    end

    test "recorded before nonces were required is still recovered", %{key: key} do
      body = Map.delete(submission(), "nonce")
      bytes = Jason.encode!(body)
      {_, admitted} = delivery(key, "POST", "/executions", bytes)
      id = record_legacy_receipt(admitted, body)

      assert %{"execution_id" => ^id, "stage" => "recorded"} =
               json_response(post_body(key, "/executions", bytes), 202)

      refute_received {:called, _}
    end
  end

  describe "a refused gateway request" do
    test "keeps the sealed request beside the reason", %{key: key} do
      step = %{hd(submission()["steps"]) | "input" => %{@input | "profile" => "other"}}
      bytes = Jason.encode!(%{submission() | "steps" => [step]})
      assert json_response(post_body(key, "/executions", bytes), 403)

      assert kinds() == ["routed_request", "policy", "request", "refusal"]
      assert open_content(entry("request")) == bytes

      assert %{"code" => "execution_forbidden", "admission_sequence" => 1} =
               Journal.metadata(entry("refusal"))

      assert_no_content_outside_envelopes()
    end

    test "records an ambiguous body, and only the reason for an oversized one", %{key: key} do
      ambiguous = ~s({"nonce":"a","nonce":"#{@secret}"})
      {conn, _} = delivery(key, "POST", "/executions", ambiguous)
      assert_error_sent 400, fn -> post(conn, "/executions", ambiguous) end
      assert open_content(entry("request")) == ambiguous
      assert Journal.metadata(entry("refusal"))["code"] == "invalid_body"

      large = Jason.encode!(%{"padding" => String.duplicate("x", 65_536)})
      assert json_response(post_body(key, "/executions", large), 400)
      assert Enum.count(kinds(), &(&1 == "request")) == 1
      assert Enum.count(kinds(), &(&1 == "refusal")) == 2
    end

    test "records refused reads", %{key: key} do
      path = "/executions/" <> UUIDv7.generate()
      {conn, _} = delivery(key, "GET", path, "")
      assert json_response(get(conn, path), 404)
      {conn, _} = delivery(key, "GET", "/journal", "", %{"principal" => "stranger"})
      assert json_response(get(conn, "/journal"), 403)

      codes = for %{kind: "refusal"} = e <- Repo.all(Entry), do: Journal.metadata(e)["code"]
      assert codes == ["execution_not_found", "journal_forbidden"]
    end
  end

  describe "a catalog search" do
    test "keeps the query and the returned operation IDs, sealed", %{key: key} do
      bytes = Jason.encode!(%{"nonce" => nonce(), "query" => "fixture.command"})

      assert %{"results" => [%{"operation_id" => "fixture.command"}]} =
               json_response(post_body(key, "/catalog/search", bytes), 200)

      search = entry("search")
      assert %{"admission_sequence" => 1} = metadata = Journal.metadata(search)
      assert Map.keys(metadata) == ["admission_sequence", "content"]

      assert Jason.decode!(open_content(search)) ==
               %{"query" => "fixture.command", "operation_ids" => ["fixture.command"]}
    end

    test "records a refusal while the catalog is down", %{key: key} do
      bytes = Jason.encode!(%{"nonce" => nonce(), "query" => "fixture.command"})
      {conn, _} = delivery(key, "POST", "/catalog/search", bytes)
      :ok = Supervisor.terminate_child(ExOS.Supervisor, ExOS.Catalog)

      try do
        assert %{"error" => %{"code" => "catalog_unavailable"}} =
                 json_response(post(conn, "/catalog/search", bytes), 503)
      after
        {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, ExOS.Catalog)
      end

      assert open_content(entry("request")) == bytes
      assert Journal.metadata(entry("refusal"))["code"] == "catalog_unavailable"
    end

    test "is not answered unless it can be recorded", %{key: key, public: public} do
      body = %{"nonce" => nonce(), "query" => "fixture.command"}
      without = Jason.encode!(Map.delete(body, "nonce"))

      assert %{"error" => %{"code" => "invalid_search"}} =
               json_response(post_body(key, "/catalog/search", without), 400)

      Repo.query!("""
      CREATE TRIGGER block_search BEFORE INSERT ON journal_entries WHEN NEW.kind = 'search'
      BEGIN SELECT RAISE(ABORT, 'unavailable'); END
      """)

      capture_log(fn ->
        assert %{"error" => %{"code" => "journal_unavailable"}} =
                 json_response(post_body(key, "/catalog/search", Jason.encode!(body)), 503)
      end)

      :ok = Keys.put(seed_without_reader(public))

      assert %{"error" => %{"code" => "reader_key_unavailable"}} =
               json_response(post_body(key, "/catalog/search", Jason.encode!(body)), 503)
    end
  end

  describe "a local dispatch" do
    test "keeps a read's input and complete response", %{caller: caller} do
      assert {:ok, %{result: result}} = dispatch(caller)
      assert result == result()

      assert Jason.decode!(open_content(entry("capability_intent"))) ==
               %{
                 "operation_id" => "fixture.command",
                 "contract_version" => "1",
                 "input" => @input
               }

      assert Jason.decode!(open_content(entry("capability_outcome"))) == result
      assert_no_content_outside_envelopes()
    end

    test "keeps the preview an approver decided on", %{caller: caller} do
      destructive()
      {:ok, %{result: plan}} = Dispatcher.dry_run(caller, "fixture.command", "1", @input)
      {:ok, :approve} = Approvals.decide(reviewer(caller), plan, :approve)
      preview = plan |> Jason.encode!() |> Jason.decode!()

      for kind <- ["approval_requested", "approval_decided"],
          do: assert(Jason.decode!(open_content(entry(kind))) == preview)

      assert {:ok, _} = dispatch(caller, plan.approval_id)
      assert Jason.decode!(open_content(entry("capability_outcome"))) == result()
      assert_no_content_outside_envelopes()
    end

    test "stores no plan digest that someone who knows the plan can compute", %{caller: caller} do
      destructive()
      {:ok, %{result: plan}} = Dispatcher.dry_run(caller, "fixture.command", "1", @input)
      stored = Journal.metadata(entry("approval_requested"))["plan_sha256"]

      binding = :erlang.term_to_binary({Command, Command.descriptor()}, [:deterministic])
      body = CanonicalJSON.encode!(Map.delete(plan, :expires_at))

      for version <- ["1", "2"] do
        domain = "exos-capability-plan/" <> version
        hash = :crypto.hash(:sha256, [domain, 0, body, 0, binding])
        bound = :crypto.hash(:sha256, [hash, <<plan.expires_at::64>>])
        refute Base.encode16(bound, case: :lower) == stored
      end

      # Another boot has another key, so an undecided plan lapses instead of matching.
      :ok = Approvals.create_plan_key()
      assert {:error, :approval_required} = Approvals.decide(reviewer(caller), plan, :approve)
    end

    test "is refused before its intent without a reader key", %{caller: caller, public: public} do
      :ok = Keys.put(seed_without_reader(public))
      assert {:error, %{code: :reader_key_unavailable}} = dispatch(caller)
      destructive()

      assert {:error, %{code: :reader_key_unavailable}} =
               Dispatcher.dry_run(caller, "fixture.command", "1", @input)

      # A caller without the grant learns nothing about the host.
      stranger = %{caller | principal: "stranger"}
      assert {:error, %{code: :unavailable}} = dispatch(stranger)

      refute_received {:called, _}
      assert Enum.uniq(kinds()) == ["capability_denied"]
      assert Repo.aggregate(Content, :count) == 0
    end
  end

  describe "a reader key that changes during work" do
    test "seals the response to the rotated key", %{caller: caller, public: public} do
      {rotated, private} = SealReader.keypair()
      during_handler(fn -> Keys.put(with_reader(public, rotated)) end)
      assert {:ok, _} = dispatch(caller)

      outcome = entry("capability_outcome")
      content = Repo.get_by!(Content, journal_sequence: outcome.sequence)
      context = Content.context(host_id(), content.id)
      assert Jason.decode!(SealReader.open(private, context, content.sealed)) == result()
      assert kinds() == ["policy", "capability_intent", "policy", "capability_outcome"]
    end

    test "seals the request again if it rotates before the intent commits", %{
      caller: caller,
      public: public
    } do
      {rotated, _} = SealReader.keypair()

      task =
        queue_dispatch(fn -> dispatch(caller) end, fn ->
          Keys.put(with_reader(public, rotated))
        end)

      assert {:ok, _} = Task.await(task)
      assert kinds() == ["policy", "capability_intent", "capability_outcome"]
    end

    test "refuses a queued gateway intent if the key is withdrawn", %{key: key, public: public} do
      bytes = Jason.encode!(submission())
      withdraw = fn -> Keys.put(seed_without_reader(public)) end
      response = queue_intent(fn -> post_body(key, "/executions", bytes) end, withdraw)

      assert %{"stage" => "denied", "error" => %{"code" => "reader_key_unavailable"}} =
               json_response(response, 503)

      refute_received {:called, _}
      refute "capability_intent" in kinds()
      assert {:ok, _} = Replay.rebuild()
    end

    test "leaves an approval unspent if the key is withdrawn before a gateway write", %{
      key: key,
      caller: caller,
      public: public
    } do
      destructive()
      {:ok, %{result: plan}} = Dispatcher.dry_run(caller, "fixture.command", "1", @input)
      {:ok, :approve} = Approvals.decide(reviewer(caller), plan, :approve)
      grants = Application.fetch_env!(:exos, Executions)
      owner = {"macus", "owner", host_id()}
      approved = put_in(grants, [owner, :approved], %{"run-once" => plan.approval_id})
      Application.put_env(:exos, Executions, approved)
      scopes = %{"scopes" => Enum.sort(["executions.mutate" | @scopes])}
      bytes = Jason.encode!(submission())
      {conn, _} = delivery(key, "POST", "/executions", bytes, scopes)

      withdraw = fn -> Keys.put(seed_without_reader(public)) end
      response = queue_intent(fn -> post(conn, "/executions", bytes) end, withdraw)

      assert %{"error" => %{"code" => "reader_key_unavailable"}} = json_response(response, 503)
      refute_received {:called, _}
      assert Repo.get!(Approval, plan.approval_id).intent_sequence == nil
    end

    test "withholds a read's response if the key is withdrawn", %{caller: caller, public: public} do
      during_handler(fn -> Keys.put(seed_without_reader(public)) end)
      assert {:error, %{code: :failed}} = dispatch(caller)

      outcome = entry("capability_outcome")

      assert %{"code" => "failed", "withheld" => "reader_key_unavailable"} =
               Journal.metadata(outcome)

      refute outcome.content_sha256
    end

    test "leaves a mutation indeterminate if the key is withdrawn", %{
      caller: caller,
      public: public
    } do
      destructive()
      {:ok, %{result: plan}} = Dispatcher.dry_run(caller, "fixture.command", "1", @input)
      {:ok, :approve} = Approvals.decide(reviewer(caller), plan, :approve)
      during_handler(fn -> Keys.put(seed_without_reader(public)) end)

      assert {:error, %{code: :indeterminate}} = dispatch(caller, plan.approval_id)

      assert %{"code" => "indeterminate", "withheld" => "reader_key_unavailable"} =
               Journal.metadata(entry("capability_outcome"))

      assert {:ok, _} = Replay.rebuild()
    end
  end

  test "an admitted request never prints its body" do
    admitted = %Admission.Admitted{body: @secret}
    refute inspect(admitted) =~ @secret
  end

  defp submission do
    step = %{
      "step_id" => "run",
      "operation_id" => "fixture.command",
      "contract_version" => "1",
      "input" => @input
    }

    %{"dispatch_id" => "run-once", "nonce" => "bm9uY2Utbm9uY2Utbm9uYw", "steps" => [step]}
  end

  defp dispatch(caller, approval \\ nil),
    do: Dispatcher.dispatch(caller, "fixture.command", "1", @input, approval)

  defp reviewer(caller), do: %{caller | principal: "reviewer", scopes: ["approvals.decide"]}

  defp destructive do
    Registry.withdraw("fixture.command")
    Application.put_env(:exos, Command, :destructive)
    :ok = Registry.register(Command)
  end

  defp during_handler(change), do: Application.put_env(:exos, :entry_content_hook, change)

  # Pauses the dispatch between its receipt and its intent, then runs `change`
  # while the intent waits for the writer, after the dispatcher's own key check.
  defp queue_intent(request, change) do
    :ok = :sys.suspend(Budget)

    task =
      try do
        task = Task.async(request)
        wait_for_receipt(200)
        :ok = :sys.suspend(Writer)
        task
      after
        :sys.resume(Budget)
      end

    try do
      wait_for_intent(Process.whereis(Writer), task.pid, 200)
      change.()
    after
      :sys.resume(Writer)
    end

    Task.await(task)
  end

  defp wait_for_receipt(0), do: flunk("the submission was not recorded")

  defp wait_for_receipt(attempts) do
    if Repo.aggregate(Execution, :count) == 0 do
      Process.sleep(5)
      wait_for_receipt(attempts - 1)
    end
  end

  defp with_reader(public, reader) do
    key_id = Base.encode16(:crypto.hash(:sha256, reader), case: :lower)
    seed = seed(public)
    %{seed | reader: %{seed.reader | public_key: reader, key_id: key_id}}
  end

  defp entry(kind), do: Repo.get_by!(Entry, kind: kind)
  defp kinds, do: Entry |> Repo.all() |> Enum.sort_by(& &1.sequence) |> Enum.map(& &1.kind)

  # The whole database, not only the metadata column, as a copied disk would show it.
  defp assert_no_content_outside_envelopes do
    tables =
      Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows |> List.flatten()

    dump =
      Enum.map_join(tables, fn table ->
        inspect(Repo.query!("SELECT * FROM \"#{table}\"").rows,
          limit: :infinity,
          printable_limit: :infinity
        )
      end)

    for private <- [@secret, "private output", "bm9uY2Utbm9uY2Utbm9uYw"],
        do: refute(dump =~ private)

    # Nor a digest of any sealed plaintext on its own, except the nonce-bearing
    # request that the gateway signed.
    for %{content_sha256: digest, kind: kind} = entry when is_binary(digest) <- Repo.all(Entry),
        kind != "request" do
      plain = :crypto.hash(:sha256, open_content(entry)) |> Base.encode16(case: :lower)
      refute dump =~ plain
    end
  end

  # What the previous release wrote for a new submission.
  defp record_legacy_receipt(%{assertion: a, journal_sequence: sequence}, body) do
    id = UUIDv7.generate()
    [step] = body["steps"]

    metadata =
      step
      |> Map.take(~w(step_id operation_id contract_version))
      |> Map.merge(%{
        "execution_id" => id,
        "admission_sequence" => sequence,
        "dispatch_id" => body["dispatch_id"],
        "request_sha256" => a.body.sha256,
        "deadline" => a.deadline
      })

    attrs =
      a
      |> Map.take([:gateway, :principal, :target])
      |> Map.merge(%{kind: "execution_recorded", metadata: metadata})

    {:ok, _} =
      Writer.run(fn ->
        {:ok, _} = Journal.append_in_transaction(attrs, now())
        {:ok, Repo.insert!(Projection.load(Execution, id))}
      end)

    id
  end

  defp post_body(key, path, bytes) do
    {conn, _} = delivery(key, "POST", path, bytes)
    post(conn, path, bytes)
  end

  defp delivery(key, method, path, bytes, extra \\ %{}) do
    headers = if method == "POST", do: [{"content-type", "application/json"}], else: []
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    claims =
      claims(
        Map.merge(
          %{
            "host" => "macus.internal",
            "method" => method,
            "path" => path,
            "api_version" => "1",
            "scopes" => @scopes,
            "headers_sha256" => Headers.sha256(headers),
            "body" => %{"length" => byte_size(bytes), "sha256" => digest}
          },
          extra
        )
      )

    request = signed_request(claims, key, headers)
    {:ok, admitted} = Admission.admit(request)

    conn =
      build_conn()
      |> Map.put(:host, claims["host"])
      |> put_req_header("exos-assertion", request.assertion)
      |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
      |> put_req_header("content-length", to_string(byte_size(bytes)))

    {Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end), admitted}
  end
end
