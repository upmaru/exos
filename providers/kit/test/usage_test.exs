defmodule ExOS.Kit.UsageTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  import ExOS.Kit.Fixture

  defmodule Uncounted do
    @moduledoc "The provider of the other tests without `c:ExOS.Kit.Handler.usage/2`."
    @behaviour ExOS.Kit.Handler
    alias ExOS.Kit.TestHandler

    @impl true
    defdelegate prepare(operation, input, context), to: TestHandler
    @impl true
    defdelegate digest(operation, plan), to: TestHandler
    @impl true
    defdelegate submit(operation, plan, digest, context), to: TestHandler
    @impl true
    defdelegate lookup(operation, ref, context), to: TestHandler
  end

  defp error({status, _, %{"error" => %{"kind" => kind}}}), do: {status, kind}

  # A callback that tells the test where it runs and waits.
  defp waiting(test) do
    fn _, _ ->
      send(test, {:counter, self()})
      receive(do: (:go -> {:ok, %{namespaces: %{}, free: nil}}))
    end
  end

  test "the answer is the provider's own, with nothing around it" do
    provider = provider()
    assert {200, _, body} = usage(provider)
    assert body == %{"namespaces" => %{"one" => %{"instances" => 2}}, "free" => nil}
    assert_received {:usage, [%{request_id: "request-1", target: "host-1"} = context]}
    assert %{execution_id: nil, step_id: nil, policy: nil, restricted: []} = context
    refute_received {_, _}
  end

  for {name, overrides, expected} <- [
        {"another target", %{"target" => "host-2"}, {409, "binding_mismatch"}},
        {"another generation", %{"generation" => "8"}, {409, "binding_mismatch"}},
        {"an unknown operation", %{"operation_id" => "thing_list"}, {404, "unknown_operation"}},
        {"a read", %{"operation_id" => "thing_get"}, {409, "read_only_operation"}},
        {"another contract version", %{"contract_version" => "1"}, {409, "unsupported_contract"}},
        {"an input", %{"input" => %{"name" => "one"}}, {400, "invalid_request"}},
        {"a namespace", %{"namespace" => "one"}, {400, "invalid_request"}}
      ] do
    test "a question with #{name} is refused before the provider is asked" do
      assert error(usage(provider(), unquote(Macro.escape(overrides)))) == unquote(expected)
      refute_received {_, _}
    end
  end

  test "a provider that cannot count answers as one from before the route, and still works" do
    provider = provider([], handler: Uncounted)
    assert error(usage(provider)) == {404, "not_found"}

    assert {200, _, %{"receipt" => %{"stage" => "completed"}}} =
             submit(provider, admitted(provider))
  end

  test "the provider's own refusal is passed on" do
    refuse = fn _, _ -> {:error, %{kind: "native", message: "no answer"}} end
    assert {422, _, %{"error" => error}} = usage(provider(usage: refuse))
    assert %{"kind" => "usage_refused", "refusal" => refusal} = error
    assert refusal == %{"kind" => "native", "message" => "no answer"}
  end

  test "an answer has at most 256 KiB" do
    # Everything around the one name.
    around = byte_size(Jason.encode!(%{"namespaces" => %{"" => 1}, "free" => nil}))

    answer = fn size ->
      name = String.duplicate("a", size - around)
      usage(provider(usage: fn _, _ -> {:ok, %{namespaces: %{name => 1}, free: nil}} end))
    end

    assert {200, _, _} = answer.(262_144)
    assert error(answer.(262_145)) == {422, "result_too_large"}
  end

  for {name, answer} <- [
        {"without what is free", {:ok, %{namespaces: %{}}}},
        {"with more than the protocol has", {:ok, %{namespaces: %{}, free: nil, names: []}}},
        {"without namespaces", {:ok, %{namespaces: nil, free: nil}}},
        {"that is not JSON", {:ok, %{namespaces: %{"one" => {1, 2}}, free: nil}}},
        {"outside the behaviour", :ok},
        {"with a refusal without a kind", {:error, :enoent}}
      ] do
    test "an answer #{name} is not handed out" do
      provider = provider(usage: fn _, _ -> unquote(Macro.escape(answer)) end)
      assert error(usage(provider)) == {500, "provider_failed"}
    end
  end

  test "counting is stopped at the deadline" do
    provider = provider(usage: waiting(self()))
    {answer, counter} = past_deadline(:counter, &usage(provider, %{}, &1))
    assert error(answer) == {504, "deadline_exceeded"}
    refute Process.alive?(counter)
  end

  test "submissions run while questions use the whole limit of the reads" do
    provider = provider([usage: waiting(self())], read_concurrency: 1, concurrency: 1)
    question = Task.async(fn -> usage(provider) end)
    assert_receive {:counter, counter}, 2_000
    assert error(usage(provider)) == {503, "busy"}
    assert {200, _, _} = submit(provider, admitted(provider))
    send(counter, :go)
    assert {200, _, _} = Task.await(question)
  end

  test "a crash is logged without what was counted" do
    log =
      capture_log(fn ->
        provider = provider(usage: fn _, _ -> raise ArgumentError, "private" end)
        assert error(usage(provider)) == {500, "provider_failed"}
      end)

    assert log =~ "ArgumentError"
    refute log =~ "private"
  end
end
