defmodule ExOS.ProviderKit.PlanTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  import ExOS.ProviderKit.Fixture
  alias ExOS.ProviderKit.Digest

  defp plan(provider, overrides \\ %{}, headers \\ []),
    do:
      request(provider.socket, "POST", "/provider/plans", envelope(headers), plan_body(overrides))

  test "a plan is returned with its digest, effects and the guard to submit under" do
    provider = provider()
    assert {200, _, body} = plan(provider)
    plan = %{"name" => "one", "resolved" => true}
    assert %{"plan" => ^plan, "effects" => %{"creates" => 1}} = body
    assert body["digest"] == Digest.of(plan)
    {200, _, manifest} = request(provider.socket, "GET", "/provider/manifest")
    assert body["guard"] == manifest["guard"]
    assert_received {:prepare, [_, context]}
    assert %{request_id: "request-1", target: "host-1", generation: "7", restricted: []} = context
    refute_received {:submit, _}
  end

  for {name, overrides, status, kind} <- [
        {"another provider", %{"provider" => "other"}, 409, "binding_mismatch"},
        {"another target", %{"target" => "host-2"}, 409, "binding_mismatch"},
        {"another generation", %{"generation" => "8"}, 409, "binding_mismatch"},
        {"an unknown operation", %{"operation_id" => "thing_delete"}, 404, "unknown_operation"},
        {"another contract version", %{"contract_version" => "1"}, 409, "unsupported_contract"},
        {"input outside the contract", %{"input" => %{"name" => 1}}, 422, "invalid_input"},
        {"an unknown field", %{"extra" => "x"}, 400, "invalid_request"},
        {"a field of the wrong type", %{"target" => 1}, 400, "invalid_request"}
      ] do
    test "#{name} is refused before the provider is asked" do
      assert {unquote(status), _, %{"error" => %{"kind" => unquote(kind)}}} =
               plan(provider(), unquote(Macro.escape(overrides)))

      refute_received {:prepare, _}
    end
  end

  test "a body that is not a JSON object or is too large is refused" do
    provider = provider()

    for {body, status, kind} <- [
          {"{", 400, "invalid_request"},
          {"[]", 400, "invalid_request"},
          {String.duplicate(" ", 1_100_000), 413, "body_too_large"}
        ] do
      assert {^status, _, %{"error" => %{"kind" => ^kind}}} =
               request(provider.socket, "POST", "/provider/plans", envelope(), body)
    end
  end

  test "the provider's own refusal is passed on" do
    refuse = fn _, _ -> {:error, %{kind: "not_found", message: "no such image"}} end

    assert {422, _, %{"error" => %{"kind" => "plan_refused", "refusal" => refusal}}} =
             plan(provider(prepare: refuse))

    assert refusal == %{"kind" => "not_found", "message" => "no such image"}
  end

  test "a preview is passed on as the provider made it" do
    shown = %{"name" => "one", "omitted" => ["password"]}

    prepare = fn input, _ ->
      {:ok, %{plan: input, digest: Digest.of(input), effects: %{}, preview: shown}}
    end

    assert {200, _, %{"preview" => ^shown}} = plan(provider(prepare: prepare))
  end

  test "a plan without a preview says so by leaving it out" do
    assert {200, _, body} = plan(provider())
    assert Enum.sort(Map.keys(body)) == ~w(digest effects guard plan)
  end

  @tag capture_log: true
  test "a plan with an unusable preview is never handed out" do
    for preview <- [nil, "text", [], {:no, :json}, %{"a" => String.duplicate("a", 600_000)}] do
      prepare = fn input, _ ->
        {:ok, %{plan: input, digest: Digest.of(input), effects: %{}, preview: preview}}
      end

      assert {500, _, %{"error" => %{"kind" => "provider_failed"}}} =
               plan(provider(prepare: prepare))
    end
  end

  test "a plan whose digest does not fit is never handed out" do
    wrong = fn input, _ -> {:ok, %{plan: input, digest: Digest.of("other"), effects: %{}}} end
    assert {500, _, %{"error" => %{"kind" => "provider_failed"}}} = plan(provider(prepare: wrong))
  end

  @tag capture_log: true
  test "a plan that is too large is never handed out" do
    large = fn _, _ ->
      plan = %{"name" => String.duplicate("a", 600_000)}
      {:ok, %{plan: plan, digest: Digest.of(plan), effects: %{}}}
    end

    assert {500, _, %{"error" => %{"kind" => "provider_failed"}}} = plan(provider(prepare: large))
  end

  test "planning is stopped at the deadline" do
    test = self()

    slow = fn _, _ ->
      send(test, {:planner, self()})
      Process.sleep(:infinity)
    end

    provider = provider(prepare: slow)

    {_, planner} =
      past_deadline(:planner, fn soon ->
        # The same answer if planning has not even started.
        assert {504, _, %{"error" => %{"kind" => "deadline_exceeded"}}} =
                 plan(provider, %{}, soon)
      end)

    refute Process.alive?(planner)
  end

  test "a crash is answered and logged without the request's contents" do
    crash = fn input, _ -> raise ArgumentError, "secret #{input["name"]}" end

    log =
      capture_log(fn ->
        assert {500, _, %{"error" => %{"kind" => "provider_failed"}}} =
                 plan(provider(prepare: crash), %{"input" => %{"name" => "private-name"}})
      end)

    assert log =~ "ArgumentError"
    refute log =~ "private-name"
  end

  test "work beyond the limit is refused, not queued" do
    test = self()

    wait = fn input, _ ->
      send(test, {:planner, self()})
      receive(do: (:go -> :ok))
      {:ok, %{plan: input, digest: Digest.of(input), effects: %{}}}
    end

    provider = provider([prepare: wait], concurrency: 1)
    first = Task.async(fn -> plan(provider) end)
    assert_receive {:planner, planner}, 2_000
    assert {503, _, %{"error" => %{"kind" => "busy"}}} = plan(provider)
    send(planner, :go)
    assert {200, _, _} = Task.await(first)
  end
end
