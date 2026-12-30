defmodule ExOS.Web.DeclaredNamespaceTest do
  @moduledoc """
  A provider whose contracts call the namespace `site`. ExOS core knows no word of Incus:
  the policy limits this provider like one with projects, from the submission to the end.
  """
  use ExOS.ProviderWriteCase

  alias ExOS.Capability.{Budget, Governance}
  alias ExOS.{PolicyFixtures, ProviderFixture}

  @create "site_create"
  @get "site_get"
  @north %{"site" => "north", "name" => "web"}
  @south %{"site" => "south", "name" => "web"}

  setup do
    text = %{"type" => "string", "minLength" => 1, "maxLength" => 63}
    input = ProviderFixture.input(%{"site" => text, "name" => text}, ["name"], "site")
    create = Map.put(input, "x-tama-scopes", ["incus.write"])
    read = Map.merge(ProviderFixture.read(), create)
    provider = scripted(operations: [{@create, create}, {@get, read}])
    # The provider names the place of its plan by its own word too.
    script(provider, :effects, effects("north"))

    # The host opens both, so only the policy tells them apart.
    entries = %{{"macus", host_id(), @create, "1"} => ["north", "south"]}
    Application.put_env(:exos, Governance, entries)
    allow(["north"])
    {:ok, provider: provider}
  end

  defp effects(site), do: effects() |> Map.delete("project") |> Map.put("site", site)

  defp allow(sites) do
    create = PolicyFixtures.grant(%{"operations" => [@create], "namespaces" => sites})
    create = %{create | "image_remotes" => ["local"]}
    # A read never fits a grant with limits.
    read = %{create | "id" => "read", "operations" => [@get], "limits" => %{}}

    approver = %{
      "principals" => ["owner"],
      "targets" => [host_id()],
      "operations" => [@create],
      "namespaces" => sites
    }

    grant(%{}, %{"grants" => [create, read], "approvers" => [approver]})
  end

  defp step(operation, input), do: body(input, %{"operation_id" => operation})

  defp waits(key, input) do
    receipt = json_response(submit(key, step(@create, input)), 202)
    assert %{"stage" => "awaiting_approval", "execution_id" => id} = receipt
    assert_received {:planned, %{"input" => ^input}}
    id
  end

  # Holds what waits for its slot until the policy has changed.
  defp held(start, change) do
    budget = Process.whereis(Budget)
    :ok = :sys.suspend(budget)
    result = start.()

    until(fn ->
      {:messages, messages} = Process.info(budget, :messages)
      Enum.any?(messages, &match?({:"$gen_call", _, {:reserve, _, _}}, &1))
    end)

    change.()
    :ok = :sys.resume(budget)
    result
  end

  test "a grant for one site allows a read and a create there", %{key: key} do
    receipt = json_response(submit(key, step(@get, @north)), 202)
    assert %{"stage" => "succeeded", "result" => %{"item" => "marked-item"}} = receipt
    assert_received {:read, %{"input" => @north}}

    id = waits(key, @north)

    # The approver of this site sees the request, and only while it is theirs.
    assert [{"approval", %{"execution_id" => ^id}}] = feed(key, "owner", ["approvals.decide"])
    allow(["south"])
    assert feed(key, "owner", ["approvals.decide"]) == []
    assert decide(key, id, decision(id, "approve")) == {403, "approval_refused"}
    allow(["north"])

    approve(key, id)
    assert_receive {:submitted, %{"execution_id" => ^id}, _}, 2_000
    reaches(id, "running", native())
  end

  test "both are refused in another site at the submission", %{key: key} do
    for operation <- [@get, @create],
        do: refused(submit(key, step(operation, @south)), 403, "execution_forbidden")

    for operation <- [@get, @create], site <- ["-north", "a/b", ""] do
      input = %{@north | "site" => site}
      refused(submit(key, step(operation, input)), 400, "invalid_input")
    end

    refute_received {:planned, _}
    refute_received {:read, _}
  end

  test "both are refused at admission if the policy opens only another site by then", ctx do
    %{key: key} = ctx
    south = fn -> allow(["south"]) end

    read = held(fn -> Task.async(fn -> submit(key, step(@get, @north)) end) end, south)
    receipt = json_response(Task.await(read, 15_000), 404)
    assert %{"stage" => "denied"} = receipt

    allow(["north"])
    id = waits(key, @north)
    held(fn -> approve(key, id) end, south)
    assert ended(id) == "not_submitted"
    assert %{"reason" => "not_permitted"} = status(key, id)

    assert entries("capability_intent") == []
    refute_received {:read, _}
    refute_received {:submitted, _, _}
  end

  test "a plan for another site than the input names is not used", ctx do
    %{key: key, provider: provider} = ctx
    without = Map.delete(effects(), "project")

    for effects <- [effects("south"), without, Map.put(without, "project", "north")] do
      script(provider, :effects, effects)
      receipt = json_response(submit(key, step(@create, @north)), 202)
      assert %{"stage" => "not_submitted", "reason" => "provider_unavailable"} = receipt
    end

    assert entries("approval_requested") == []
  end

  test "an agent that names no site gets those it can choose from", %{key: key} do
    unnamed = %{"name" => "web"}

    # A read takes the only one, and a create never does.
    assert %{"stage" => "succeeded"} = json_response(submit(key, step(@get, unnamed)), 202)
    assert_received {:read, %{"input" => @north}}
    error = refused(submit(key, step(@create, unnamed)), 400, "project_required")
    assert error["projects"] == ["north"]

    allow(["north", "south"])

    for operation <- [@get, @create] do
      error = refused(submit(key, step(operation, unnamed)), 400, "project_required")
      assert error["projects"] == ["north", "south"]
    end
  end

  test "the catalog says which field it is", %{key: key} do
    agent = %{"principal" => "agent:claude", "scopes" => ["incus.write"]}
    search = %{"query" => "site", "nonce" => nonce()}
    found = json_response(signed(key, "POST", "/catalog/search", search, agent), 200)
    assert [@create, @get] = found["results"] |> Enum.map(& &1["operation_id"]) |> Enum.sort()

    for contract <- found["results"] do
      assert %{"namespace_field" => "site", "resource_fields" => ["site"]} = contract
      refute contract["usage"] =~ "Without project"
    end
  end
end
