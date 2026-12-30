defmodule ExOS.Providers.WritesTest do
  @moduledoc "Which operations of a provider are writes, and what ExOS makes of their plans."
  use ExOS.DataCase

  import ExOS.ScriptedProvider

  alias ExOS.Policy.Request
  alias ExOS.ProviderFixture
  alias ExOS.Providers.Writes

  @input %{"project" => "agents", "name" => "web"}

  setup do
    [{_, create}] = operations()
    read = Map.merge(create, ProviderFixture.read())
    everywhere = Map.merge(create, ProviderFixture.input(%{"type" => "string"}))
    others = [{"instance_read", read}, {"host_write", everywhere}]
    provider = scripted(operations: operations() ++ others)
    {:ok, {descriptor, write}} = Writes.resolve(host_id(), operation())
    {:ok, provider: provider, descriptor: descriptor, write: write}
  end

  test "a write is governed, needs an approval and acts in one project", c do
    assert %{governed: true, effects: :destructive, approval: :required} = c.descriptor
    assert %{resource_fields: ["project"], idempotent: false} = c.descriptor
    assert [{descriptor, _}] = Writes.active(host_id())
    assert descriptor == c.descriptor
    assert Writes.resolve("other", operation()) == :error
    assert Writes.resolve(host_id(), "other") == :error
    assert Writes.resolve(nil, operation()) == :error
    assert Writes.active("other") == []
  end

  test "an operation with the mark of a read, or without a project, is no write", _ do
    for other <- ["instance_read", "host_write"] do
      assert {:ok, _, _} = ExOS.Providers.resolve(host_id(), other)
      assert Writes.resolve(host_id(), other) == :error
    end

    assert [{%{operation_id: "incus_instance_create"}, _}] = Writes.active(host_id())
  end

  test "is found and current only while its provider is active as it was", c do
    assert Writes.current?(c.write)
    other = %{c.write | binding: %{c.write.binding | generation: "8"}}
    refute Writes.current?(other)
    ProviderFixture.stop(c.provider.entry, c.provider.server)
    inactive()
    refute Writes.current?(c.write)
    assert Writes.resolve(host_id(), operation()) == :error
  end

  test "a plan is judged by its effects and kept as the provider made it", c do
    assert {:ok, request, preview, held} = Writes.plan(c.write, @input, 1_000)
    assert Request.plan?(request)
    assert %{namespace: "agents", instance_type: "container"} = request
    assert request.plan_digest == plan_digest()
    assert preview["name"] == "web"
    assert held.plan == %{"marked-plan" => "web"}
    assert %{digest: digest, guard: "guard-1", restricted: []} = held
    assert digest == plan_digest()
    assert_received {:planned, %{"input" => @input, "generation" => "7"}}
    refute_received {:submitted, _, _}
  end

  test "restricted settings are named, also those that the provider cannot tell", c do
    config = [
      %{"key" => "security.nesting", "restricted" => true},
      %{"key" => "raw.lxc", "restricted" => nil},
      %{"key" => "limits.cpu", "restricted" => false}
    ]

    script(c.provider, :effects, Map.put(effects(), "config", config))
    assert {:ok, _, _, held} = Writes.plan(c.write, @input, 1_000)

    assert held.restricted == [
             %{"kind" => "config", "name" => "security.nesting"},
             %{"kind" => "config", "name" => "raw.lxc"}
           ]
  end

  test "a plan that cannot be judged is not used", c do
    for key <- Map.keys(effects()) do
      script(c.provider, :effects, Map.delete(effects(), key))
      assert Writes.plan(c.write, @input, 1_000) == :unavailable
      script(c.provider, :effects, Map.put(effects(), key, %{"other" => [1]}))
      assert Writes.plan(c.write, @input, 1_000) == :unavailable
    end
  end

  test "only the provider itself refuses", c do
    for {answer, expected} <- [
          {error(422, "plan_refused"), :refused},
          {error(422, "invalid_input"), :refused},
          {error(503, "busy"), :unavailable},
          {error(500, "surprise"), :unavailable},
          {{200, %{"plan" => %{}}}, :unavailable}
        ] do
      script(c.provider, :plan, fn _ -> answer end)
      assert Writes.plan(c.write, @input, 1_000) == expected
    end

    ProviderFixture.stop(c.provider.entry, c.provider.server)
    assert Writes.plan(c.write, @input, 1_000) == :unavailable
  end

  test "a receipt has the ID that the protocol gives it" do
    digest = :crypto.hash(:sha256, ~s(["execution","step"]))

    assert Writes.receipt_id("execution", "step") ==
             "sha256:" <> Base.encode16(digest, case: :lower)
  end
end
