defmodule ExOS.CapabilityPolicyTest do
  use ExOS.DataCase, async: false

  alias ExOS.Capability.Registry
  alias ExOS.{Dispatcher, Journal}
  alias ExOS.Journal.Entry

  defmodule ProfileRead do
    @behaviour ExOS.Capability

    @impl true
    def descriptor do
      identifier = %{"type" => "string", "maxLength" => 32}

      %{
        operation_id: "fixture.profile",
        contract_version: "1",
        description: "Read a profile in a workspace.",
        permissions: ["profile.read", "workspace.read"],
        resource_fields: ["profile", "workspace"],
        namespace_field: nil,
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "profile" => identifier,
            "workspace" => identifier,
            "query" => identifier
          },
          "required" => ["profile", "workspace"],
          "additionalProperties" => false
        },
        result_schema: %{
          "type" => "object",
          "properties" => %{"active" => %{"type" => "boolean"}},
          "required" => ["active"],
          "additionalProperties" => false
        },
        effects: :read_only,
        idempotent: true,
        failure_codes: [:not_found],
        approval: :none,
        rollback: :not_applicable
      }
    end

    @impl true
    def execute(context, input) do
      send(ExOS.CapabilityPolicyTest, {:called, context, input})
      {:ok, %{"active" => true}}
    end
  end

  @operation "fixture.profile"
  @key {"local", "alice", "pi", @operation, "1"}
  @permissions ["profile.read", "workspace.read"]
  @caller %{gateway: "local", principal: "alice", target: "pi", scopes: @permissions}
  @a %{"profile" => "alpha", "workspace" => "one"}
  @b %{"profile" => "beta", "workspace" => "two"}
  @grant_a %{resources: @a, permissions: @permissions}
  @grant_b %{resources: @b, permissions: @permissions}

  setup do
    provision_reader()
    Process.register(self(), __MODULE__)
    previous = Application.fetch_env(:exos, Dispatcher)

    on_exit(fn ->
      Registry.withdraw(@operation)

      case previous do
        {:ok, old} -> Application.put_env(:exos, Dispatcher, old)
        :error -> Application.delete_env(:exos, Dispatcher)
      end
    end)

    :ok = Registry.register(ProfileRead)
    grant([@grant_a])
  end

  test "scoped discovery and dispatch bind the trusted local identity to the same resources" do
    descriptor = ProfileRead.descriptor()
    assert [^descriptor] = Dispatcher.discover(@caller, @a)
    assert {:ok, ^descriptor} = Dispatcher.describe(@caller, @operation)
    assert [] == Dispatcher.discover(@caller, @b)
    assert [] == Dispatcher.discover(@caller, %{"profile" => "alpha"})
    assert [] == Dispatcher.discover(@caller, %{})
    refute_received {:called, _, _}

    input = Map.put(@a, "query", "status")
    assert {:ok, %{correlation_id: id, result: %{"active" => true}}} = read(@caller, input)
    assert_received {:called, %{principal: "alice", target: "pi", correlation_id: ^id}, ^input}
    refute_received {:called, _, _}
  end

  test "cross-profile denial is attributable and keeps its arguments sealed" do
    input = Map.merge(@a, %{"profile" => "private-profile", "query" => "secret"})
    assert {:error, %{code: :unavailable, correlation_id: id}} = read(@caller, input)
    refute_received {:called, _, _}
    assert [%{kind: "policy"}, entry] = Repo.all(Entry)

    assert %{kind: "capability_denied", principal: "alice", gateway: "local", target: "pi"} =
             entry

    assert Map.delete(Journal.metadata(entry), "content") == %{
             "code" => "unavailable",
             "correlation_id" => id,
             "operation_id" => @operation
           }

    refute entry.metadata =~ "private-profile"
    assert %{"input" => ^input} = entry |> open_content() |> Jason.decode!()
    assert {:ok, 2} = Journal.verify_chain()
  end

  test "revoking one resource after discovery preserves only the remaining grant" do
    grant([@grant_a, @grant_b])
    assert [descriptor] = Dispatcher.discover(@caller, @a)
    grant([@grant_b])

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dispatch(
               @caller,
               descriptor.operation_id,
               descriptor.contract_version,
               @a
             )

    assert [] == Dispatcher.discover(@caller, @a)
    refute_received {:called, _, _}
    assert {:ok, _} = read(@caller, @b)
    assert_received {:called, _, @b}
    Application.delete_env(:exos, Dispatcher)
    hidden(@caller)
    refute_received {:called, _, _}
  end

  test "distinct grants cannot be combined across resources or permissions" do
    grant([@grant_a, @grant_b])
    mixed = %{@a | "workspace" => "two"}
    assert [] == Dispatcher.discover(@caller, mixed)
    assert {:error, %{code: :unavailable}} = read(@caller, mixed)

    grant([
      %{@grant_a | permissions: ["profile.read"]},
      %{@grant_a | permissions: ["workspace.read"]}
    ])

    hidden(@caller)
    refute_received {:called, _, _}
  end

  test "a resource grant is specific to every identity field, operation, version and scope" do
    for caller <- [
          %{@caller | gateway: "macus"},
          %{@caller | principal: "bob"},
          %{@caller | target: "other"},
          %{@caller | scopes: ["profile.read"]},
          %{@caller | scopes: @permissions ++ ["*"]}
        ] do
      hidden(caller)
    end

    for key <- [put_elem(@key, 3, "other.read"), put_elem(@key, 4, "2")] do
      Application.put_env(:exos, Dispatcher, %{key => [@grant_a]})
      hidden(@caller)
    end

    refute_received {:called, _, _}
  end

  test "resource-independent permission lists and malformed grants cannot grant scoped reads" do
    for grants <- [
          @permissions,
          [],
          :all,
          [%{resources: @a}],
          [%{@grant_a | resources: %{"profile" => "alpha"}}],
          [%{@grant_a | resources: %{@a | "profile" => "*"}}],
          [%{@grant_a | resources: %{@a | "profile" => String.duplicate("a", 33)}}],
          [Map.put(@grant_a, :expires, 1)]
        ] do
      grant(grants)
      hidden(@caller)
    end

    refute_received {:called, _, _}
  end

  test "input cannot substitute a principal or omit required resources" do
    for input <- [Map.put(@a, "principal", "bob"), Map.delete(@a, "profile")] do
      assert {:error, %{code: :invalid_input}} = read(@caller, input)
    end

    refute_received {:called, _, _}
  end

  test "a failed denial journal write never opens access" do
    Repo.query!(
      "CREATE TRIGGER reject_denial BEFORE INSERT ON journal_entries BEGIN SELECT RAISE(ABORT, 'unavailable'); END"
    )

    assert {:error, %{code: :journal_unavailable}} = read(@caller, @b)
    refute_received {:called, _, _}
  end

  defp grant(grants), do: Application.put_env(:exos, Dispatcher, %{@key => grants})
  defp read(caller, input), do: Dispatcher.dispatch(caller, @operation, "1", input)

  defp hidden(caller) do
    assert [] == Dispatcher.discover(caller, @a)
    assert {:error, :unavailable} = Dispatcher.describe(caller, @operation)
    assert {:error, %{code: :unavailable}} = read(caller, @a)
  end
end
