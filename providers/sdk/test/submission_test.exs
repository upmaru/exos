defmodule ExOS.ProviderKit.SubmissionTest do
  use ExUnit.Case, async: true
  import ExOS.ProviderKit.Fixture
  alias ExOS.ProviderKit.{Bundle, Digest, Receipts, Server}

  @id Receipts.id("exec-1", "step-1")

  defmodule DigestHandler do
    @moduledoc "The name in the plan says how its digest ends."
    @behaviour ExOS.ProviderKit.Handler
    alias ExOS.ProviderKit.TestHandler

    @impl true
    def digest(_, %{"name" => "crash"}), do: raise("no digest")

    def digest(_, %{"name" => "slow"}) do
      send(__MODULE__, {:digest, self()})
      Process.sleep(:infinity)
    end

    defdelegate digest(id, plan), to: TestHandler
    @impl true
    defdelegate prepare(id, input, context), to: TestHandler
    @impl true
    defdelegate submit(id, plan, digest, context), to: TestHandler
    @impl true
    defdelegate lookup(id, ref, context), to: TestHandler
    @impl true
    defdelegate read(id, input, context), to: TestHandler
  end

  defp error({status, _, %{"error" => %{"kind" => kind}}}), do: {status, kind}
  defp stage({200, _, %{"receipt" => %{"stage" => stage}}}), do: stage

  defp waiting(test) do
    fn _, _ ->
      send(test, {:submitter, self()})
      receive(do: (:go -> :ok))
      {:completed, nil, %{"status" => "created"}}
    end
  end

  defp submissions(count \\ 0) do
    receive do
      {:submit, _} -> submissions(count + 1)
    after
      50 -> count
    end
  end

  defp forget_lookups do
    receive do
      {:lookup, _} -> forget_lookups()
    after
      0 -> :ok
    end
  end

  defp change_state(directory, sql) do
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(directory, "receipts.sqlite3"))
    :ok = Exqlite.Sqlite3.execute(db, sql)
    Exqlite.Sqlite3.close(db)
  end

  defp restart(provider, callbacks \\ []) do
    :ok = stop_supervised(provider.name)
    provider(callbacks, state_directory: provider.directory)
  end

  test "an admitted plan is submitted once, with what ExOS admitted" do
    provider = provider()
    restricted = [%{"kind" => "config", "name" => "a"}, %{"kind" => "device", "name" => "b"}]
    {submission, digest} = admitted(provider, %{"restricted" => restricted})

    assert {200, _, %{"receipt" => receipt}} = submit(provider, {submission, digest})
    assert_received {:submit, [plan, ^digest, context]}
    assert plan == submission["plan"]
    assert %{execution_id: "exec-1", step_id: "step-1", policy: "policy-1"} = context
    assert context.restricted == [config: "a", device: "b"]

    assert %{
             "id" => @id,
             "stage" => "completed",
             "result" => %{"status" => "created"},
             "native_ref" => %{"operation_id" => "op-1"},
             "plan_digest" => ^digest,
             "error" => nil
           } = receipt

    # The plan itself, the policy and the admitted settings are not in the receipt.
    refute Map.has_key?(receipt, "plan")
    assert {200, _, %{"receipt" => ^receipt}} = receipt(provider, @id)
  end

  test "a plan that ExOS did not admit is refused without a receipt" do
    provider = provider()
    {submission, digest} = admitted(provider)
    changed = put_in(submission, ["plan", "name"], "two")
    other = Digest.of("another plan")

    assert error(submit(provider, {submission, nil})) == {400, "missing_plan_digest"}
    assert error(submit(provider, {submission, other})) == {409, "plan_not_admitted"}
    assert error(submit(provider, {submission, "sha256:x"})) == {409, "plan_not_admitted"}
    assert error(submit(provider, {changed, digest})) == {409, "plan_not_admitted"}

    assert submissions() == 0
    assert error(receipt(provider, @id)) == {404, "not_found"}
  end

  for {name, overrides, expected} <- [
        {"another provider", %{"provider" => "other"}, {409, "binding_mismatch"}},
        {"another target", %{"target" => "host-2"}, {409, "binding_mismatch"}},
        {"another generation", %{"generation" => "8"}, {409, "binding_mismatch"}},
        {"an unknown operation", %{"operation_id" => "thing_delete"}, {404, "unknown_operation"}},
        {"another contract version", %{"contract_version" => "1"}, {409, "unsupported_contract"}},
        {"another guard", %{"guard" => "older"}, {409, "guard_mismatch"}},
        {"a malformed restricted setting", %{"restricted" => [%{"kind" => "all"}]},
         {400, "invalid_request"}},
        {"no step", %{"step_id" => nil}, {400, "invalid_request"}},
        {"an unknown field", %{"force" => "x"}, {400, "invalid_request"}}
      ] do
    test "a submission with #{name} is refused without a receipt" do
      provider = provider()
      admitted = admitted(provider, unquote(Macro.escape(overrides)))
      assert error(submit(provider, admitted)) == unquote(expected)
      assert submissions() == 0
      assert error(receipt(provider, @id)) == {404, "not_found"}
    end
  end

  @tag capture_log: true
  test "a plan whose digest is not known in time, or at all, is refused without a receipt" do
    # The callback has no context that could name the test.
    Process.register(self(), DigestHandler)
    provider = provider([], handler: DigestHandler)
    {submission, digest} = admitted(provider)
    named = &{put_in(submission, ["plan", "name"], &1), digest}

    {answer, digesting} = past_deadline(:digest, &submit(provider, named.("slow"), &1))
    assert error(answer) == {504, "deadline_exceeded"}
    refute Process.alive?(digesting)
    assert error(submit(provider, named.("crash"))) == {409, "plan_not_admitted"}

    assert submissions() == 0
    assert error(receipt(provider, @id)) == {404, "not_found"}
    # Nothing was claimed, so the step can still be submitted.
    assert stage(submit(provider, {submission, digest})) == "completed"
  end

  test "concurrent and later repeats get the one receipt" do
    provider = provider(submit: waiting(self()))
    admitted = admitted(provider)

    # In the order in which they come. The work goes on until the others have their answer.
    stages =
      1..8
      |> Task.async_stream(fn _ -> submit(provider, admitted) end,
        max_concurrency: 8,
        ordered: false
      )
      |> Stream.with_index(1)
      |> Enum.map(fn {{:ok, answer}, count} ->
        if count == 7 do
          assert_receive {:submitter, submitter}, 2_000
          send(submitter, :go)
        end

        stage(answer)
      end)

    assert stages == List.duplicate("claimed", 7) ++ ["completed"]
    assert stage(submit(provider, admitted)) == "completed"
    assert submissions() == 1
  end

  test "a repeat of a step with other content is a conflict" do
    provider = provider()
    {submission, digest} = admitted(provider)
    assert stage(submit(provider, {submission, digest})) == "completed"

    for change <- [
          %{"policy" => "policy-2"},
          %{"restricted" => [%{"kind" => "config", "name" => "a"}]}
        ] do
      assert error(submit(provider, {Map.merge(submission, change), digest})) ==
               {409, "receipt_conflict"}
    end

    plan = %{"name" => "two"}
    changed = {%{submission | "plan" => plan}, Digest.of(plan)}
    assert error(submit(provider, changed)) == {409, "receipt_conflict"}
    assert submissions() == 1
  end

  test "a submission is stopped at its deadline, is indeterminate and is never repeated" do
    {{provider, admitted, answer}, submitter} =
      past_deadline(:submitter, fn soon ->
        # An earlier try does not count.
        submissions()
        provider = provider(submit: waiting(self()))
        admitted = admitted(provider)
        {provider, admitted, submit(provider, admitted, soon)}
      end)

    refute Process.alive?(submitter)
    assert {200, _, %{"receipt" => receipt}} = answer
    assert %{"stage" => "indeterminate", "error" => %{"kind" => "timeout"}} = receipt
    assert stage(submit(provider, admitted)) == "indeterminate"
    assert submissions() == 1
  end

  test "a caller that disconnects does not stop the submission" do
    provider = provider(submit: waiting(self()))
    {submission, digest} = admitted(provider)
    body = Jason.encode!(submission)
    headers = [{"content-length", byte_size(body)}, {"exos-plan-digest", digest}]
    client = connect(provider.socket)
    :ok = :gen_tcp.send(client, [head("POST", "/provider/submissions", envelope(headers)), body])
    assert_receive {:submitter, submitter}, 2_000
    :gen_tcp.close(client)
    # The provider has noticed that its caller is gone.
    listener = Module.concat(provider.name, ExOS.ProviderKit.Listener)
    eventually(fn -> :ranch.procs(listener, :connections) == [] end)
    assert stage(receipt(provider, @id)) == "claimed"
    send(submitter, :go)
    eventually(fn -> stage(receipt(provider, @id)) == "completed" end)
    assert submissions() == 1
  end

  for {name, outcome, stage, kind} <- [
        {"accepted work", {:accepted, %{"operation_id" => "op-1"}}, "accepted", nil},
        {"a certain refusal", {:not_submitted, %{kind: "conflict", message: "exists"}},
         "not_submitted", "conflict"},
        {"an unknown outcome", {:indeterminate, nil}, "indeterminate", "unknown_outcome"},
        {"a result outside the contract", {:completed, nil, %{"status" => 1}}, "indeterminate",
         "invalid_result"},
        {"a result that is not JSON", {:completed, nil, %{"status" => {:a, :b}}}, "indeterminate",
         "invalid_result"},
        {"acceptance without a reference", {:accepted, nil}, "indeterminate", "invalid_result"},
        {"an answer outside the behaviour", :ok, "indeterminate", "invalid_result"}
      ] do
    test "#{name} is recorded as #{stage} and spends the receipt" do
      provider = provider(submit: fn _, _ -> unquote(Macro.escape(outcome)) end)
      admitted = admitted(provider)
      assert {200, _, %{"receipt" => receipt}} = submit(provider, admitted)
      assert receipt["stage"] == unquote(stage)
      assert receipt["error"]["kind"] == unquote(kind)
      assert stage(submit(provider, admitted)) == unquote(stage)
      assert submissions() == 1
    end
  end

  @tag capture_log: true
  test "a crash while submitting is indeterminate" do
    provider = provider(submit: fn _, _ -> raise "lost" end)
    assert {200, _, %{"receipt" => receipt}} = submit(provider, admitted(provider))
    assert %{"stage" => "indeterminate", "error" => %{"kind" => "crashed"}} = receipt
  end

  test "a process that the handler linked cannot leave a dead submission claimed" do
    provider =
      provider(
        submit: fn _, _ ->
          spawn_link(fn -> exit(:lost) end)
          Process.sleep(:infinity)
        end
      )

    assert stage(submit(provider, admitted(provider))) in ["claimed", "indeterminate"]
    assert stage(receipt(provider, @id)) == "indeterminate"
  end

  test "after a restart a receipt is recovered through its native reference only" do
    provider = provider(submit: fn _, _ -> {:accepted, %{"operation_id" => "op-9"}} end)
    admitted = admitted(provider)
    assert stage(submit(provider, admitted)) == "accepted"

    # The backend cannot be asked, then still runs the work, then has finished it.
    provider = restart(provider)
    assert stage(receipt(provider, @id)) == "accepted"
    provider = restart(provider, lookup: fn _, _ -> :running end)
    assert stage(receipt(provider, @id)) == "accepted"
    provider = restart(provider, lookup: fn _, _ -> :unknown end)
    assert stage(receipt(provider, @id)) == "indeterminate"
    provider = restart(provider, lookup: fn _, _ -> {:completed, %{"status" => "created"}} end)
    assert {200, _, %{"receipt" => receipt}} = receipt(provider, @id)

    assert %{"stage" => "completed", "result" => %{"status" => "created"}, "error" => nil} =
             receipt

    assert_received {:lookup, [%{"operation_id" => "op-9"}, %{execution_id: "exec-1"}]}

    assert stage(submit(provider, admitted)) == "completed"
    assert submissions() == 1
  end

  for {name, opts} <- [
        {"target", [target: "host-2"]},
        {"generation", [generation: "8"]},
        {"contract version", [contract_version: "3"]}
      ] do
    test "a receipt from another #{name} is readable but never looked up" do
      provider = provider(submit: fn _, _ -> {:accepted, %{"operation_id" => "op-9"}} end)
      submit(provider, admitted(provider))
      :ok = stop_supervised(provider.name)
      # The provider with the receipt's own binding may have looked it up.
      forget_lookups()
      opts = [state_directory: provider.directory] ++ unquote(opts)
      provider = provider([lookup: fn _, _ -> {:completed, %{"status" => "created"}} end], opts)

      assert {200, _, %{"receipt" => receipt}} = receipt(provider, @id)
      assert %{"stage" => "accepted", "target" => "host-1", "generation" => "7"} = receipt
      refute_received {:lookup, _}
    end
  end

  @tag capture_log: true
  test "a submission whose workers crash is indeterminate without a restart of the guard" do
    test = self()

    provider =
      provider(
        submit: fn _, _ ->
          send(test, :submitting)
          Process.sleep(:infinity)
        end
      )

    admitted = admitted(provider)
    receipts = Module.concat(provider.name, Receipts)
    guard = Receipts.guard(receipts)
    client = Task.async(fn -> submit(provider, admitted, soon(60_000)) end)
    assert_receive :submitting, 2_000
    provider.name |> Module.concat(Work) |> Process.whereis() |> Process.exit(:kill)
    # The caller is told at once, long before its deadline.
    assert stage(Task.await(client)) in ["claimed", "indeterminate"]

    assert Receipts.guard(receipts) == guard
    assert {:ok, %{"stage" => "indeterminate"}} = Receipts.fetch(receipts, @id)
    assert submissions() == 1
  end

  test "a provider that stops while it submits has an indeterminate receipt afterwards" do
    test = self()

    provider =
      provider(
        submit: fn _, _ ->
          send(test, :submitting)
          Process.sleep(:infinity)
        end
      )

    admitted = admitted(provider)
    # The deadline is far away, so only the restart can end this submission.
    client = Task.async(fn -> catch_error(submit(provider, admitted, soon(60_000))) end)
    assert_receive :submitting, 2_000
    provider = restart(provider)
    Task.await(client)
    assert {200, _, %{"receipt" => receipt}} = receipt(provider, @id)
    assert %{"stage" => "indeterminate", "error" => nil, "native_ref" => nil} = receipt
    assert stage(submit(provider, admitted)) == "indeterminate"
    assert submissions() == 1
  end

  test "a step admitted before the state was lost can never be submitted" do
    provider = provider()
    admitted = admitted(provider)
    assert stage(submit(provider, admitted)) == "completed"
    :ok = stop_supervised(provider.name)

    # The same binding with an empty state directory.
    provider = provider()
    assert error(receipt(provider, @id)) == {404, "not_found"}
    assert error(submit(provider, admitted)) == {409, "guard_mismatch"}
    assert submissions() == 1
  end

  @tag capture_log: true
  test "nothing is submitted when the receipt cannot be written" do
    provider = provider()
    admitted = admitted(provider)
    change_state(provider.directory, "DROP TABLE receipts")

    assert error(submit(provider, admitted)) == {503, "guard_unavailable"}
    assert submissions() == 0
  end

  @tag capture_log: true
  test "an outcome that cannot be recorded is still answered as it was" do
    directory = directory()

    drop = fn _, _ ->
      change_state(directory, "DROP TABLE receipts")
      {:completed, %{"operation_id" => "op-1"}, %{"status" => "created"}}
    end

    provider = provider([submit: drop], state_directory: directory)
    assert {200, _, %{"receipt" => receipt}} = submit(provider, admitted(provider))
    assert %{"stage" => "completed", "native_ref" => %{"operation_id" => "op-1"}} = receipt
  end

  @tag capture_log: true
  test "a submission whose receipt cannot be read has an unknown outcome" do
    directory = directory()

    drop = fn _, _ ->
      change_state(directory, "DROP TABLE receipts")
      # The submission's own process ends without an answer.
      {:links, [worker]} = Process.info(self(), :links)
      Process.exit(worker, :kill)
      Process.sleep(:infinity)
    end

    provider = provider([submit: drop], state_directory: directory)
    assert error(submit(provider, admitted(provider))) == {500, "outcome_unknown"}
  end

  test "state of an unknown version is not started over" do
    provider = provider()
    :ok = stop_supervised(provider.name)
    change_state(provider.directory, "PRAGMA user_version = 9")

    assert_raise RuntimeError, ~r/unknown state version 9/, fn ->
      provider([], state_directory: provider.directory)
    end
  end

  test "a finished receipt never changes" do
    provider = provider()
    submit(provider, admitted(provider))
    receipts = Module.concat(provider.name, Receipts)

    assert {:ok, %{"stage" => "completed"}} =
             Receipts.record(receipts, @id, %{stage: "indeterminate"})
  end

  test "a provider without operations serves health, observation and its manifest" do
    bundle = Bundle.routed(provider: "routed", version: "1")
    provider = provider([], bundle: bundle, handler: nil)
    assert {200, _, manifest} = request(provider.socket, "GET", "/provider/manifest")
    assert %{"operations" => [], "cassette" => nil, "protocols" => ["exos-provider/1"]} = manifest
    body = plan_body(%{"provider" => "routed"})

    assert {404, "unknown_operation"} =
             error(request(provider.socket, "POST", "/provider/plans", envelope(), body))

    assert is_atom(Server.outcomes(provider.name))
  end
end
