defmodule ExOS.DispatcherTest do
  use ExOS.DataCase, async: false

  alias ExOS.Capability.{Audit, Registry}
  alias ExOS.{Dispatcher, Journal, UUIDv7}
  alias ExOS.Journal.Entry

  defmodule Fixture do
    @behaviour ExOS.Capability

    @impl true
    def descriptor do
      %{
        operation_id: "fixture.read",
        contract_version: "1",
        description: "Read a fixture by name.",
        input_schema: object(%{"name" => %{"type" => "string", "maxLength" => 8}}),
        result_schema:
          object(%{"count" => %{"type" => "integer"}, "ready" => %{"type" => "boolean"}}),
        permissions: ["fixture.read", "host.inspect"],
        resource_fields: [],
        namespace_field: nil,
        effects: :read_only,
        idempotent: true,
        failure_codes: [:not_found],
        approval: :none,
        rollback: :not_applicable
      }
    end

    defp object(properties) do
      %{
        "type" => "object",
        "properties" => properties,
        "required" => Map.keys(properties),
        "additionalProperties" => false
      }
    end

    @impl true
    def execute(context, %{"name" => name}) do
      send(ExOS.DispatcherTest, {:called, context, name})

      read(name)
    end

    def execute(context, _) do
      send(ExOS.DispatcherTest, {:called, context, :invalid})
      {:error, :failed}
    end

    defp read("hang") do
      send(ExOS.DispatcherTest, {:worker, self()})
      Process.sleep(:infinity)
    end

    defp read("missing"), do: {:error, :not_found}
    defp read("broken"), do: {:ok, %{"ready" => true, "count" => 0, "private" => "secret"}}
    defp read("wrong"), do: {:ok, %{"ready" => 1, "count" => true}}
    defp read("large"), do: {:ok, %{"ready" => true, "count" => 9_007_199_254_740_992}}
    defp read("error"), do: {:error, :private_reason}
    defp read("raise"), do: raise("private reason")
    defp read("exit"), do: exit(:private_reason)
    defp read("throw"), do: throw(:private_reason)
    defp read("invalid"), do: :unexpected
    defp read(_), do: {:ok, %{"ready" => true, "count" => 2}}
  end

  defmodule Candidate do
    def descriptor, do: Process.get(:candidate, Fixture.descriptor())
    def execute(_, _), do: {:error, :failed}
  end

  defmodule MissingHandler do
    def descriptor, do: Fixture.descriptor()
  end

  defmodule BrokenDescriptor do
    def descriptor, do: raise("bad descriptor")
    def execute(_, _), do: {:error, :failed}
  end

  @operation "fixture.read"
  @key {"local", "alice", "pi", @operation, "1"}
  @permissions ["fixture.read", "host.inspect"]
  @caller %{gateway: "local", principal: "alice", target: "pi", scopes: @permissions}
  @input %{"name" => "example"}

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

    Application.put_env(:exos, Dispatcher, %{@key => @permissions})
    :ok = Registry.register(Fixture)
  end

  test "public projection contains the complete contract and no implementation binding" do
    descriptor = Fixture.descriptor()
    assert {:ok, {^descriptor, Fixture}} = Registry.resolve(@operation)
    assert {:ok, ^descriptor} = Dispatcher.describe(@caller, @operation)
    assert Jason.decode!(Jason.encode!(descriptor))["effects"] == "read_only"
    refute_received {:called, _, _}
  end

  test "duplicates, missing metadata and failed callbacks leave the first binding callable" do
    assert {:error, :duplicate_operation} = Registry.register(Candidate)

    for module <- [MissingHandler, BrokenDescriptor, nil, "Fixture"] do
      assert {:error, :invalid_capability} = Registry.register(module)
    end

    for field <- Map.keys(Fixture.descriptor()) do
      reject(Map.delete(Fixture.descriptor(), field))
    end

    assert {:ok, _} = dispatch(@input)
    assert_received {:called, _, "example"}
  end

  test "unsafe policies and unsupported schema keywords are refused before publication" do
    descriptor = Fixture.descriptor()

    for {field, value} <- [
          operation_id: "read",
          operation_id: "fixture..read",
          contract_version: "",
          description: "  ",
          permissions: [],
          permissions: ["*"],
          resource_fields: ["missing"],
          resource_fields: ["name", "name"],
          resource_fields: :all,
          effects: :write,
          idempotent: false,
          failure_codes: [:private_reason],
          approval: :required,
          rollback: :supported,
          implementation: Fixture,
          input_schema: %{},
          result_schema: Map.put(descriptor.result_schema, "additionalProperties", true)
        ] do
      reject(Map.put(descriptor, field, value))
    end

    reject(put_in(descriptor, [:input_schema, "required"], ["other"]))
    scoped = %{descriptor | resource_fields: ["name"]}
    reject(put_in(scoped, [:input_schema, "required"], []))
    reject(put_in(scoped, [:input_schema, "properties", "name"], %{"type" => "integer"}))
    reject(put_in(descriptor, [:input_schema, "properties", "name", "pattern"], "^a"))
    reject(put_in(descriptor, [:input_schema, "properties", "name", "maxLength"], 0))
  end

  test "successful reads return only validated output and correlate with the handler" do
    assert [Fixture.descriptor()] == Dispatcher.discover(@caller, %{})
    assert [] == Dispatcher.discover(@caller, %{"profile" => "alpha"})

    assert {:ok, %{result: %{"ready" => true, "count" => 2}, correlation_id: id}} =
             dispatch(@input)

    assert {:ok, ^id} = UUIDv7.cast(id)
    context = Map.put(@caller, :correlation_id, id)
    assert_received {:called, ^context, "example"}
    refute_received {:called, _, _}
    assert {:ok, %{correlation_id: second}} = dispatch(%{"name" => String.duplicate("👋", 8)})
    refute id == second
  end

  test "invalid inputs never reach the handler" do
    for input <- [
          nil,
          [],
          %{},
          %{name: "x"},
          %{"name" => 1},
          %{"name" => <<255>>},
          %{"name" => "123456789"},
          %{"name" => "ok", "principal" => "alice"}
        ] do
      assert {:error, %{code: :invalid_input, correlation_id: id}} = dispatch(input)
      assert {:ok, ^id} = UUIDv7.cast(id)
    end

    refute_received {:called, _, _}
  end

  test "discovery confers no rights after withdrawal or on a different version" do
    assert {:ok, _} = Dispatcher.describe(@caller, @operation)
    assert {:error, %{code: :unavailable}} = Dispatcher.dispatch(@caller, @operation, "2", @input)
    :ok = Registry.withdraw(@operation)

    for op <- [@operation, "missing.read", nil] do
      assert {:error, :unavailable} = Dispatcher.describe(@caller, op)
      assert {:error, %{code: :unavailable}} = Dispatcher.dispatch(@caller, op, "1", @input)
    end

    refute_received {:called, _, _}
  end

  test "hidden operations reveal no validation details and require every scope and host grant" do
    assert {:ok, _} = Dispatcher.describe(@caller, @operation)

    for caller <- [
          nil,
          %{},
          %{@caller | principal: "bob"},
          %{@caller | target: "vm"},
          %{@caller | gateway: "other"},
          %{@caller | scopes: ["fixture.read"]}
        ] do
      unavailable(caller)
    end

    for grants <- [%{@key => ["host.inspect"]}, %{@key => :all}, %{}] do
      Application.put_env(:exos, Dispatcher, grants)
      unavailable(@caller)
    end

    refute_received {:called, _, _}
  end

  test "declared failures are correlated and private failures and malformed results are contained" do
    assert {:error, %{code: :not_found, correlation_id: id}} = dispatch(%{"name" => "missing"})
    assert_received {:called, %{correlation_id: ^id}, "missing"}

    for name <- ~w(broken wrong large error raise exit throw invalid) do
      assert {:error, %{code: :failed, correlation_id: id} = error} = dispatch(%{"name" => name})
      assert map_size(error) == 2
      assert_received {:called, %{correlation_id: ^id}, ^name}
    end

    refute_received {:called, _, _}
    assert {:ok, _} = dispatch(@input)
  end

  test "a timeout stops the worker without retrying" do
    dispatch_limits(%{timeout_ms: 300})
    assert {:error, %{code: :limit_exceeded}} = dispatch(%{"name" => "hang"})
    assert_received {:called, _, "hang"}
    assert_received {:worker, pid}
    refute Process.alive?(pid)
    refute_received {:called, _, _}
  end

  test "the output budget counts canonical bytes and allows exact fits" do
    result = %{"ready" => true, "count" => 2}
    size = byte_size(ExOS.CanonicalJSON.encode!(result))
    dispatch_limits(%{max_output_bytes: size})
    assert {:ok, %{result: ^result}} = dispatch(@input)
    dispatch_limits(%{max_output_bytes: size - 1})
    assert {:error, %{code: :limit_exceeded}} = dispatch(@input)
  end

  test "invalid budget configuration blocks new work" do
    dispatch_limits(%{max_concurrent: 1, per_principal: 2})
    assert {:error, %{code: :unavailable}} = dispatch(@input)
    refute_received {:called, _, _}
  end

  test "a stalled worker retains the principal's slot after caller death until timeout" do
    dispatch_limits(%{max_concurrent: 2, per_principal: 1, timeout_ms: 1_500})

    Application.put_env(:exos, Dispatcher, %{
      @key => @permissions,
      put_elem(@key, 1, "bob") => @permissions
    })

    {caller, caller_ref} = spawn_monitor(fn -> dispatch(%{"name" => "hang"}) end)
    assert_receive {:called, _, "hang"}, 1_000
    assert_receive {:worker, worker}, 1_000
    worker_ref = Process.monitor(worker)

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}, 1_000
    assert {:error, %{code: :limit_exceeded}} = dispatch(@input)
    refute_received {:called, _, _}
    assert {:ok, _} = Dispatcher.dispatch(%{@caller | principal: "bob"}, @operation, "1", @input)
    assert_received {:called, %{principal: "bob"}, "example"}
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 3_000
    assert {:ok, _} = dispatch(@input)
    refute worker in Task.Supervisor.children(ExOS.DispatchWorkers)
  end

  test "a full pool rejects work without spawning a worker or recording an intent" do
    workers =
      for _ <- 1..8 do
        {:ok, pid} =
          Task.Supervisor.start_child(ExOS.DispatchWorkers, fn -> Process.sleep(15_000) end)

        pid
      end

    on_exit(fn ->
      Enum.each(workers, &Task.Supervisor.terminate_child(ExOS.DispatchWorkers, &1))
    end)

    pool = Process.whereis(ExOS.DispatchWorkers)
    :erlang.trace(pool, true, [:procs])

    try do
      assert {:error, %{code: :limit_exceeded}} = dispatch(@input)
      ref = :erlang.trace_delivered(pool)
      assert_receive {:trace_delivered, ^pool, ^ref}, 1_000
      refute_received {:trace, ^pool, :spawn, _, _}
    after
      :erlang.trace(pool, false, [:procs])
    end

    assert [%Entry{kind: "policy"}, %Entry{kind: "capability_denied"}] = Repo.all(Entry)
    refute_received {:called, _, _}
  end

  @operator %{gateway: "local", principal: "owner", target: "pi", scopes: ["journal.read"]}

  describe "capability audit" do
    setup do
      previous = Application.fetch_env(:exos, Audit)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:exos, Audit, old)
          :error -> Application.delete_env(:exos, Audit)
        end
      end)

      Application.put_env(:exos, Audit, %{
        {"local", "owner", "pi"} => ["journal.read"],
        {"local", "owner", "vm"} => ["journal.read"]
      })
    end

    test "operators retrieve only the correlated intent and outcome in journal order" do
      assert {:ok, %{correlation_id: id}} = dispatch(%{"name" => "private"})
      assert {:error, %{code: :not_found}} = dispatch(%{"name" => "missing"})
      assert {:ok, [intent, outcome]} = Audit.lookup(@operator, id)

      assert %{kind: "capability_intent", principal: "alice", gateway: "local", target: "pi"} =
               intent

      assert intent.metadata == %{
               "correlation_id" => id,
               "operation_id" => @operation,
               "contract_version" => "1",
               "decision" => "allow"
             }

      assert outcome.kind == "capability_outcome"
      assert outcome.sequence > intent.sequence

      assert outcome.metadata == %{
               "correlation_id" => id,
               "operation_id" => @operation,
               "contract_version" => "1",
               "intent_sequence" => intent.sequence,
               "code" => "ok"
             }

      # The reader key's policy entry comes first.
      assert {:ok, 5} = Journal.verify_chain()
    end

    test "a failed intent write stops the read before the handler" do
      reject_entry("capability_intent")
      assert {:error, %{code: :journal_unavailable}} = dispatch(@input)
      refute_received {:called, _, _}
      assert Repo.aggregate(Entry, :count) == 0
    end

    test "a failed outcome write withholds the result and leaves the intent without replay" do
      reject_entry("capability_outcome")
      assert {:error, %{code: :journal_unavailable, correlation_id: id}} = dispatch(@input)
      assert_received {:called, %{correlation_id: ^id}, "example"}
      refute_received {:called, _, _}
      assert {:ok, [%{kind: "capability_intent"}]} = Audit.lookup(@operator, id)
    end

    test "the grant is rechecked after the intent commit" do
      task =
        queue_dispatch(fn -> dispatch(@input) end, fn ->
          Application.delete_env(:exos, Dispatcher)
        end)

      assert {:error, %{code: :unavailable, correlation_id: id}} = Task.await(task)
      refute_received {:called, _, _}
      assert {:ok, [_, %{metadata: %{"code" => "revoked"}}]} = Audit.lookup(@operator, id)
    end

    test "sensitive inputs, invalid output and exception messages stay out of history" do
      for name <- ~w(broken raise) do
        assert {:error, %{code: :failed, correlation_id: id} = response} =
                 dispatch(%{"name" => name})

        assert {:ok, [_, %{metadata: %{"code" => "failed"}}] = entries} =
                 Audit.lookup(@operator, id)

        refute inspect({response, entries}) =~ ~r/secret|private reason/
      end

      assert {:error, %{code: :invalid_input, correlation_id: id}} =
               dispatch(%{"secret" => "secret"})

      assert {:ok, [%{metadata: %{"code" => "invalid_input"}}]} = Audit.lookup(@operator, id)

      for entry <- Repo.all(Entry) do
        refute entry.metadata =~ ~r/secret|private reason|broken|raise|ready/
      end
    end

    test "denials require a current operator grant and scope for the exact target" do
      assert {:error, %{code: :unavailable, correlation_id: id}} =
               Dispatcher.dispatch(%{@caller | principal: "bob"}, @operation, "1", @input)

      assert {:ok, [%{kind: "capability_denied", principal: "bob"}]} = Audit.lookup(@operator, id)

      for caller <- [
            %{@operator | target: "vm"},
            %{@operator | principal: "alice"},
            %{@operator | gateway: "other"},
            %{@operator | scopes: []},
            nil
          ] do
        assert {:error, :unavailable} = Audit.lookup(caller, id)
      end

      assert {:error, :unavailable} = Audit.lookup(@operator, "invalid")
      assert {:error, :unavailable} = Audit.lookup(@operator, UUIDv7.generate())
      Application.delete_env(:exos, Audit)
      assert {:error, :unavailable} = Audit.lookup(@operator, id)
    end
  end

  defp reject_entry(kind) do
    Repo.query!("""
    CREATE TRIGGER reject_event BEFORE INSERT ON journal_entries
    WHEN NEW.kind = '#{kind}' BEGIN SELECT RAISE(ABORT, 'unavailable'); END
    """)
  end

  defp reject(descriptor) do
    Process.put(:candidate, descriptor)
    assert {:error, :invalid_capability} = Registry.register(Candidate)
  end

  defp dispatch(input), do: Dispatcher.dispatch(@caller, @operation, "1", input)

  defp unavailable(caller) do
    assert {:error, :unavailable} = Dispatcher.describe(caller, @operation)

    for input <- [@input, %{}] do
      assert {:error, %{code: :unavailable, correlation_id: id}} =
               Dispatcher.dispatch(caller, @operation, "1", input)

      assert {:ok, ^id} = UUIDv7.cast(id)
    end
  end
end
