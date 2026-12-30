defmodule ExOS.GatewayReadFixture do
  @moduledoc "A resource-bound read shared by the local, Phoenix and Unix socket tests."
  @behaviour ExOS.Capability
  import ExUnit.Callbacks, only: [on_exit: 1]
  alias ExOS.Capability.Registry
  alias ExOS.{Dispatcher, Executions, GatewayFixtures}

  @input %{"profile" => "alpha"}
  @permissions ["fixture.read"]

  def input, do: @input
  def scopes, do: ["executions.read", "executions.submit" | @permissions]

  def install do
    Process.register(self(), __MODULE__)
    :ok = Registry.register(__MODULE__)
    previous = for key <- [Dispatcher, Executions], do: {key, Application.fetch_env(:exos, key)}

    on_exit(fn ->
      Registry.withdraw("fixture.read")

      Enum.each(previous, &restore/1)
    end)

    host = GatewayFixtures.host_id()

    Application.put_env(:exos, Dispatcher, %{
      {"macus", "owner", host, "fixture.read", "1"} => [
        %{permissions: @permissions, resources: @input}
      ]
    })

    grant([{"fixture.read", "1", @input}])
  end

  defp restore({key, {:ok, value}}), do: Application.put_env(:exos, key, value)
  defp restore({key, :error}), do: Application.delete_env(:exos, key)

  def grant(allowed) do
    Application.put_env(:exos, Executions, %{
      {"macus", "owner", GatewayFixtures.host_id()} => %{read_own: true, submit: allowed}
    })
  end

  @impl true
  def descriptor do
    %{
      operation_id: "fixture.read",
      contract_version: "1",
      description: "Read the selected profile.",
      input_schema: schema("profile"),
      result_schema: schema("value"),
      permissions: @permissions,
      resource_fields: ["profile"],
      namespace_field: nil,
      effects: :read_only,
      idempotent: true,
      failure_codes: [:not_found],
      approval: :none,
      rollback: :not_applicable
    }
  end

  defp schema(field) do
    %{
      "type" => "object",
      "properties" => %{field => %{"type" => "string", "maxLength" => 32}},
      "required" => [field],
      "additionalProperties" => false
    }
  end

  @impl true
  def execute(context, input) do
    send(__MODULE__, {:read, context, input})
    {:ok, %{"value" => "private-result"}}
  end
end
