defmodule ExOS.Lifecycle.GraphsTest do
  use ExUnit.Case, async: true

  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.Lifecycle
  alias ExOS.Policy.Installation

  @graphs %{
    Execution => [
      {"recorded", "dispatch", "running"},
      {"recorded", "expire", "not_submitted"},
      {"recorded", "refuse", "denied"},
      {"running", "fail", "failed"},
      {"running", "lose", "indeterminate"},
      {"running", "revoke", "denied"},
      {"running", "succeed", "succeeded"}
    ],
    Approval => [
      {"approved", "consume", "consumed"},
      {"approved", "expire", "expired"},
      {"pending", "approve", "approved"},
      {"pending", "deny", "denied"},
      {"pending", "expire", "expired"}
    ],
    Installation => [{"active", "end", "ended"}]
  }

  # What the entries in a journal say, with every outcome code that ExOS writes.
  @entries %{
    Execution =>
      [
        {"capability_intent", %{}, "running"},
        {"capability_denied", %{"code" => "unavailable"}, "denied"},
        {"execution_not_submitted", %{}, "not_submitted"},
        {"capability_outcome", %{"code" => "ok"}, "succeeded"},
        {"capability_outcome", %{"code" => "revoked"}, "denied"},
        {"capability_outcome", %{"code" => "indeterminate"}, "indeterminate"}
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

  test "nothing leaves a final state" do
    final = [
      {Execution, ~w(succeeded denied indeterminate failed not_submitted)},
      {Approval, ~w(denied expired consumed)},
      {Installation, ~w(ended)}
    ]

    for {schema, states} <- final, state <- states, {_, name, _} <- @graphs[schema] do
      refute Lifecycle.next_state(struct!(schema, current_state: state), name)
    end
  end
end
