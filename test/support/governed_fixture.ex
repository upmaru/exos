defmodule ExOS.GovernedFixture do
  @moduledoc """
  A governed write and read of a scripted provider. It counts nothing itself: every
  contact arrives at the test process as `{:planned, _}` or `{:called, _, _}`.
  """
  use Agent

  alias ExOS.Policy.Request
  alias ExOS.PolicyFixtures

  defmodule Write do
    @moduledoc false
    @behaviour ExOS.Capability
    @impl true
    def descriptor do
      %{
        ExOS.GovernedFixture.descriptor("fixture.create", "incus.write")
        | effects: :destructive,
          idempotent: false,
          approval: :required,
          rollback: :unsupported
      }
      |> Map.put(:max_input_bytes, 96)
    end

    @impl true
    defdelegate plan(context, input), to: ExOS.GovernedFixture
    @impl true
    defdelegate execute(context, input), to: ExOS.GovernedFixture
  end

  defmodule Read do
    @moduledoc false
    @behaviour ExOS.Capability
    @impl true
    def descriptor, do: ExOS.GovernedFixture.descriptor("fixture.inspect", "incus.read")
    @impl true
    defdelegate plan(context, input), to: ExOS.GovernedFixture
    @impl true
    defdelegate execute(context, input), to: ExOS.GovernedFixture
  end

  @operations ["fixture.create", "fixture.inspect"]

  def operations, do: @operations

  @doc "The host's entry for the write, in `projects` behind the gateway `macus`."
  def allow_writes(projects, target \\ PolicyFixtures.target()) do
    entries = %{{"macus", target, "fixture.create", "1"} => projects}
    Application.put_env(:exos, ExOS.Capability.Governance, entries)
  end

  @doc "Starts the provider. Its answers go to `test`."
  def start_link(test) do
    Agent.start_link(fn -> %{test: test, plan: fn plan -> {:ok, plan} end} end, name: __MODULE__)
  end

  @doc "Changes what the provider resolves a call to."
  def resolve_with(fun), do: Agent.update(__MODULE__, &%{&1 | plan: fun})

  def descriptor(id, permission) do
    text = %{"type" => "string", "maxLength" => 32}

    %{
      operation_id: id,
      contract_version: "1",
      description: "Handle one named instance.",
      governed: true,
      input_schema: object(%{"project" => text, "name" => text}),
      result_schema: object(%{"done" => %{"type" => "boolean"}}),
      permissions: [permission],
      resource_fields: ["project"],
      namespace_field: "project",
      effects: :read_only,
      idempotent: true,
      failure_codes: [:not_found],
      approval: :none,
      rollback: :not_applicable
    }
  end

  @doc "The documents' grant, for the fixture's own operations."
  def grant(overrides \\ %{}),
    do: PolicyFixtures.grant(Map.merge(%{"operations" => @operations}, overrides))

  @doc "A document of `kind` as JSON that covers the fixture."
  def document(kind, overrides \\ %{}) do
    approver = %{
      "principals" => ["owner"],
      "targets" => [Map.get(overrides, "target", PolicyFixtures.target())],
      "operations" => @operations,
      "namespaces" => ["agents"]
    }

    kind
    |> PolicyFixtures.fields(%{"grants" => [grant()], "approvers" => [approver]})
    |> Map.merge(overrides)
    |> Jason.encode!()
  end

  def plan(_context, input) do
    %{test: test, plan: resolve} = Agent.get(__MODULE__, & &1)
    send(test, {:planned, input})

    plan = PolicyFixtures.plan(%{namespace: input["project"]}) |> Map.take(Request.plan_fields())

    case resolve.(plan) do
      {:ok, plan} -> {:ok, plan, preview(plan, input)}
      {:without_preview, plan} -> {:ok, plan}
      other -> other
    end
  end

  @doc "What the approver sees. It names the config keys of the plan, and shows only limits."
  def preview(plan, input) do
    keys = for %{key: key} <- list(plan, :config), do: key
    {shown, hidden} = Enum.split_with(keys, &String.starts_with?(&1, "limits."))

    devices =
      for {device, at} <- Enum.with_index(list(plan, :devices)),
          do: {"#{device[:type]}#{at}", device}

    restricted = for {name, device} <- devices, device[:restricted] != false, do: name

    %{
      "project" => input["project"],
      "name" => input["name"],
      "config" => Map.new(shown, &{&1, "1"}),
      "devices" => Map.new(devices, fn {name, device} -> {name, %{"type" => device[:type]}} end),
      "restricted" => %{
        "config" => for(%{key: key, restricted: true} <- list(plan, :config), do: key),
        "devices" => restricted
      },
      "omitted" => %{"config" => hidden, "devices" => %{}}
    }
  end

  # A test can also resolve to something that is no plan.
  defp list(plan, field) do
    case Map.get(plan, field) do
      items when is_list(items) -> for i <- items, is_map(i), do: i
      _ -> []
    end
  end

  def execute(context, input) do
    send(Agent.get(__MODULE__, & &1.test), {:called, context, input})
    {:ok, %{"done" => true}}
  end

  defp object(properties) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => Map.keys(properties),
      "additionalProperties" => false
    }
  end
end
