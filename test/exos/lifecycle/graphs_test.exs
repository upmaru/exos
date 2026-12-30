defmodule ExOS.Lifecycle.GraphsTest do
  use ExUnit.Case, async: true

  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.Lifecycle
  alias ExOS.Normals.Normal
  alias ExOS.Policy.Installation

  @graphs %{
    Execution => [
      {"awaiting_approval", "dispatch", "running"},
      {"awaiting_approval", "expire", "not_submitted"},
      {"awaiting_approval", "withhold", "not_submitted"},
      {"indeterminate", "fail", "failed"},
      {"indeterminate", "succeed", "succeeded"},
      {"indeterminate", "void", "not_submitted"},
      {"recorded", "await", "awaiting_approval"},
      {"recorded", "dispatch", "running"},
      {"recorded", "expire", "not_submitted"},
      {"recorded", "refuse", "denied"},
      {"recorded", "withhold", "not_submitted"},
      {"running", "accept", "running"},
      {"running", "fail", "failed"},
      {"running", "lose", "indeterminate"},
      {"running", "revoke", "denied"},
      {"running", "succeed", "succeeded"},
      {"running", "void", "not_submitted"}
    ],
    Approval => [
      {"approved", "consume", "consumed"},
      {"approved", "expire", "expired"},
      {"pending", "approve", "approved"},
      {"pending", "deny", "denied"},
      {"pending", "expire", "expired"}
    ],
    Installation => [{"active", "end", "ended"}],
    Normal => [{"active", "replace", "replaced"}, {"active", "withdraw", "withdrawn"}]
  }

  # What the entries in a journal say, with every outcome code that ExOS writes.
  @entries %{
    Execution =>
      [
        {"approval_requested", %{}, "awaiting_approval"},
        {"capability_intent", %{}, "running"},
        {"capability_accepted", %{}, "running"},
        {"capability_denied", %{"code" => "unavailable"}, "denied"},
        {"execution_not_submitted", %{}, "not_submitted"},
        {"execution_not_submitted", %{"reason" => "restarted"}, "not_submitted"},
        {"capability_outcome",
         %{"code" => "revoked", "submitted" => false, "reason" => "expired"}, "not_submitted"},
        {"capability_outcome", %{"code" => "ok"}, "succeeded"},
        {"capability_outcome", %{"code" => "revoked"}, "denied"},
        {"capability_outcome", %{"code" => "indeterminate"}, "indeterminate"},
        {"capability_reconciled", %{"code" => "ok"}, "succeeded"},
        {"capability_reconciled", %{"code" => "failed"}, "failed"},
        {"capability_reconciled",
         %{"code" => "revoked", "submitted" => false, "reason" => "provider_refused"},
         "not_submitted"}
      ] ++
        for code <-
              ~w(not_found unavailable limit_exceeded failed incomplete transfer_limit approval_required) do
          {"capability_outcome", %{"code" => code}, "failed"}
        end,
    Approval => [
      {"approval_decided", %{"decision" => "approve"}, "approved"},
      {"approval_decided", %{"decision" => "deny"}, "denied"},
      {"approval_expired", %{}, "expired"},
      {"capability_intent", %{}, "consumed"}
    ],
    # The revision that was active before the entry.
    Normal => [
      {"normal", %{"event" => "set"}, "replaced"},
      {"normal", %{"event" => "withdrawn"}, "withdrawn"}
    ]
  }

  for {schema, graph} <- @graphs do
    test "#{inspect(schema)} has exactly these transitions" do
      %{module: module, lock: :lock_version} =
        Enum.find(unquote(schema).governors(), &(&1.governs == :current_state))

      assert Enum.sort(for t <- module.all(), do: {t.from, t.via, t.to}) ==
               unquote(Macro.escape(graph))
    end

    # The feed names a state from the entry alone.
    test "a transition of #{inspect(schema)} leads to one state, whatever the state before" do
      for {from, name, to} <- unquote(Macro.escape(graph)) do
        assert Lifecycle.next_state(struct!(unquote(schema), current_state: from), name) == to
        assert Lifecycle.state_after(unquote(schema), name) == to
      end
    end
  end

  test "each entry stands for one transition" do
    for {schema, entries} <- @entries, {kind, metadata, state} <- entries do
      assert Lifecycle.state_after(schema, schema.event(kind, metadata)) == state
    end
  end

  test "an execution has exactly the stages of the contract" do
    states = for {from, _, to} <- @graphs[Execution], state <- [from, to], uniq: true, do: state

    assert Enum.sort(states) ==
             ~w(awaiting_approval denied failed indeterminate not_submitted recorded running succeeded)

    for other <- ~w(pending accepted completed), do: refute(other in states)
  end

  test "only the end of an execution that never started has a reason, and a known one" do
    for {kind, metadata, state} <- @entries[Execution] do
      assert is_binary(Execution.reason(kind, metadata)) == (state == "not_submitted")
    end

    assert Execution.reason("execution_not_submitted", %{}) == "expired"

    for reason <-
          ~w(approval_denied expired not_permitted plan_refused provider_refused provider_unavailable limit_exceeded refusal_limit restarted) do
      assert Execution.reason("execution_not_submitted", %{"reason" => reason}) == reason
      assert Execution.stage("not_submitted", reason) == %{stage: "not_submitted", reason: reason}
    end

    for reason <- ["no_approver", "", nil] do
      assert_raise FunctionClauseError, fn ->
        Execution.reason("execution_not_submitted", %{"reason" => reason})
      end
    end
  end

  test "a correction can only say how it ended" do
    for code <- ["indeterminate", "revoked", "unavailable", nil] do
      assert_raise FunctionClauseError, fn ->
        Execution.event("capability_reconciled", %{"code" => code})
      end
    end
  end

  test "an ID of a provider's backend has a known form" do
    for id <- ["01234567-89ab-cdef-0123-456789abcdef", "op_1:2.3", String.duplicate("a", 128)],
        do: assert(Execution.native_operation_id?(id))

    for id <- [
          "",
          String.duplicate("a", 129),
          "a b",
          "a\n",
          "a/b",
          "<b>",
          "\e[2J",
          "é",
          <<255>>,
          1,
          nil,
          %{}
        ],
        do: refute(Execution.native_operation_id?(id))
  end

  test "nothing leaves a final state" do
    final = [
      {Execution, ~w(succeeded denied failed not_submitted)},
      {Approval, ~w(denied expired consumed)},
      {Installation, ~w(ended)},
      {Normal, ~w(replaced withdrawn)}
    ]

    for {schema, states} <- final, state <- states, {_, name, _} <- @graphs[schema] do
      refute Lifecycle.next_state(struct!(schema, current_state: state), name)
    end
  end
end
