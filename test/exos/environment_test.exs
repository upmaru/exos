defmodule ExOS.EnvironmentTest do
  use ExOS.DataCase, async: false
  alias ExOS.Capability.Registry
  alias ExOS.{Catalog, Dispatcher, Environment}
  alias ExOS.Environment.Describe

  # No platform provider is invoked during discovery.
  for {name, operation} <- [
        {__MODULE__.Launch, "application.launch"},
        {__MODULE__.Run, "process.invoke"}
      ] do
    defmodule name do
      @behaviour ExOS.Capability
      @id operation
      @impl true
      def descriptor do
        %{
          Describe.descriptor()
          | operation_id: @id,
            permissions: [@id],
            effects: :destructive,
            approval: :required,
            rollback: :unsupported,
            idempotent: false
        }
      end

      @impl true
      def execute(_, _), do: raise("discovery cannot execute a workload")
    end
  end

  @list "environment.list"
  @describe "environment.describe"
  @read "environment.read"
  @launch "application.launch"
  @run "process.invoke"
  @caller %{gateway: "local", principal: "agent", target: "host", scopes: [@read, @launch, @run]}
  @mac %{
    os: "macos",
    architecture: "arm64",
    kind: "host",
    ready: true,
    operations: %{@launch => "1"}
  }
  @guest %{
    os: "linux",
    architecture: "x86_64",
    kind: "guest",
    ready: false,
    operations: %{@run => "1"}
  }

  setup do
    provision_reader()
    saved = for key <- [Environment, Dispatcher], do: {key, Application.fetch_env(:exos, key)}

    on_exit(fn ->
      for id <- [@list, @describe, @launch, @run], do: Registry.withdraw(id)

      for {key, value} <- saved do
        case value do
          {:ok, prior} -> Application.put_env(:exos, key, prior)
          :error -> Application.delete_env(:exos, key)
        end
      end
    end)

    for handler <- [Environment.List, Environment.Describe, __MODULE__.Launch, __MODULE__.Run],
        do: :ok = Registry.register(handler)

    inventory(%{"mac-desktop" => @mac, "linux-dev" => @guest, "hidden" => @guest})
    policy(["mac-desktop", "linux-dev"])
    :ok
  end

  defp inventory(entries), do: Application.put_env(:exos, Environment, %{"host" => entries})

  defp grant(id, permission),
    do: %{permissions: [permission], resources: %{"environment" => id}}

  defp policy(ids) do
    Application.put_env(:exos, Dispatcher, %{
      {"local", "agent", "host", @list, "1"} => [@read],
      {"local", "agent", "host", @describe, "1"} => Enum.map(ids, &grant(&1, @read)),
      {"local", "agent", "host", @launch, "1"} => [grant("mac-desktop", @launch)],
      {"local", "agent", "host", @run, "1"} => [grant("linux-dev", @run)]
    })
  end

  defp details(id, caller \\ @caller),
    do: Dispatcher.dispatch(caller, @describe, "1", %{"environment" => id})

  test "a single host exposes separate contracts, platform and readiness for two fixtures" do
    assert {:ok, %{result: %{"environments" => ["linux-dev", "mac-desktop"]}}} =
             Dispatcher.dispatch(@caller, @list, "1", %{})

    assert {:ok,
            %{
              result: %{
                "environment" => "mac-desktop",
                "os" => "macos",
                "architecture" => "arm64",
                "kind" => "host",
                "ready" => true,
                "operations" => [@launch]
              }
            }} = details("mac-desktop")

    assert {:ok,
            %{
              result: %{
                "environment" => "linux-dev",
                "os" => "linux",
                "architecture" => "x86_64",
                "kind" => "guest",
                "ready" => false,
                "operations" => [@run]
              }
            }} = details("linux-dev")

    inventory(%{"linux-dev" => %{@guest | kind: "host", ready: true}})

    assert {:ok, %{result: %{"environments" => ["linux-dev"]}}} =
             Dispatcher.dispatch(@caller, @list, "1", %{})

    assert {:ok, %{result: %{"kind" => "host", "ready" => true, "operations" => [@run]}}} =
             details("linux-dev")

    assert {:error, %{code: :unavailable}} = details("mac-desktop")
  end

  test "cannot enumerate another principal, gateway or host or inject discovery attributes" do
    for caller <- [
          %{@caller | principal: "other"},
          %{@caller | gateway: "other"},
          %{@caller | target: "other"},
          %{@caller | scopes: [@run]}
        ] do
      assert {:ok, %{results: []}} = Catalog.search(caller, %{"query" => @list})
      assert {:error, %{code: :unavailable}} = Dispatcher.dispatch(caller, @list, "1", %{})
      assert {:error, %{code: :unavailable}} = details("linux-dev", caller)
    end

    for id <- ["hidden", "unknown"], do: assert({:error, %{code: :unavailable}} = details(id))

    for input <- [
          %{},
          %{"environment" => "linux-dev", "ready" => true},
          %{"environment" => "linux-dev", "scopes" => [@launch]}
        ] do
      assert {:error, %{code: :invalid_input}} =
               Dispatcher.dispatch(@caller, @describe, "1", input)
    end
  end

  test "operation visibility requires current scope, version, registration and exact environment grant" do
    assert {:ok, %{result: %{"operations" => []}}} =
             details("linux-dev", %{@caller | scopes: [@read]})

    inventory(%{"linux-dev" => %{@guest | operations: %{@run => "2"}}})
    assert {:ok, %{result: %{"operations" => []}}} = details("linux-dev")
    inventory(%{"linux-dev" => @guest, "second" => @guest})
    policy(["linux-dev", "second"])
    assert {:ok, %{result: %{"operations" => []}}} = details("second")
    :ok = Registry.withdraw(@run)
    assert {:ok, %{result: %{"operations" => []}}} = details("linux-dev")
    policy(["second"])
    assert {:error, %{code: :unavailable}} = details("linux-dev")
    :ok = Registry.withdraw(@describe)

    assert {:ok, %{result: %{"environments" => []}}} =
             Dispatcher.dispatch(@caller, @list, "1", %{})
  end

  test "invalid or oversized operator inventories fail closed" do
    for invalid <- [
          %{"../escape" => @guest},
          %{"linux-dev" => %{@guest | ready: "yes"}},
          %{"linux-dev" => %{@guest | operations: %{@launch => "1"}}},
          %{"linux-dev" => Map.put(@guest, :secret, "private")},
          Map.new(1..33, &{to_string(&1), @guest})
        ] do
      inventory(invalid)
      assert {:error, %{code: :unavailable}} = Dispatcher.dispatch(@caller, @list, "1", %{})
      assert {:error, %{code: :unavailable}} = details("linux-dev")
    end
  end
end
