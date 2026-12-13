defmodule ExOS.Dispatcher do
  @moduledoc """
  Transport-independent entry point for trusted adapters. The host authenticates
  the caller and supplies its identity and scopes separately from operation input.
  Discovery never grants permission to invoke a capability.
  """

  alias ExOS.Capability.{Audit, Policy, Registry, Schema}
  alias ExOS.UUIDv7

  @timeout 5_000

  @type caller :: %{
          gateway: String.t(),
          principal: String.t(),
          target: String.t(),
          scopes: [String.t()]
        }
  @type outcome ::
          {:ok, %{correlation_id: UUIDv7.t(), result: map()}}
          | {:error,
             %{
               correlation_id: UUIDv7.t(),
               code: ExOS.Capability.failure() | :invalid_input | :journal_unavailable
             }}

  @doc "Lists permitted public contracts for one exact resource binding."
  @spec discover(caller(), map()) :: [ExOS.Capability.descriptor()]
  def discover(caller, resources) do
    Registry.descriptors()
    |> Enum.filter(&(resources in Policy.bindings(caller, &1)))
    |> Enum.sort_by(& &1.operation_id)
  catch
    :exit, _ -> []
  end

  @doc "Looks up a contract if the caller has at least one complete grant."
  @spec describe(caller(), String.t()) ::
          {:ok, ExOS.Capability.descriptor()} | {:error, :unavailable}
  def describe(caller, operation_id) do
    with {:ok, descriptor, _module, _bindings} <- resolve(caller, operation_id),
         do: {:ok, descriptor}
  end

  @spec dispatch(caller(), String.t(), String.t(), map()) :: outcome()
  def dispatch(caller, operation_id, version, input) do
    id = UUIDv7.generate()

    case attempt(caller, operation_id, version, input, id) do
      {:ok, result} -> {:ok, %{correlation_id: id, result: result}}
      {:error, code} -> {:error, %{correlation_id: id, code: code}}
    end
  end

  defp attempt(caller, operation_id, version, input, id) do
    with {:ok, descriptor, module} <- authorize(caller, operation_id, version, input),
         context =
           caller |> Map.take([:gateway, :principal, :target]) |> Map.put(:correlation_id, id),
         {:ok, intent} <- Audit.intent(context, descriptor) do
      result = run(fn -> invoke(caller, context, descriptor, module, input) end)
      Audit.finish(intent, result)
    else
      {:error, :journal_unavailable} = error -> error
      {:error, code} -> Audit.reject(caller, operation_id, id, code)
    end
  end

  defp run(fun) do
    task = Task.Supervisor.async_nolink(ExOS.DispatchWorkers, fn -> bounded(fun) end)

    case Task.yield(task, @timeout) do
      {:ok, outcome} ->
        outcome

      {:exit, :killed} ->
        {:error, :limit_exceeded}

      {:exit, _reason} ->
        {:error, :failed}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :limit_exceeded}
    end
  rescue
    # Task.Supervisor rejects new children when the pool is full.
    RuntimeError -> {:error, :limit_exceeded}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  # The caller may disappear before it can shut down a stalled worker.
  defp bounded(fun) do
    {:ok, timer} = :timer.kill_after(@timeout)

    try do
      fun.()
    after
      :timer.cancel(timer)
    end
  end

  # Policy and registration can change while the intent is waiting for SQLite.
  # Never run a replacement binding under an earlier binding's intent.
  defp invoke(caller, context, descriptor, module, input) do
    case authorize(caller, descriptor.operation_id, descriptor.contract_version, input) do
      {:ok, ^descriptor, ^module} -> validate_result(module.execute(context, input), descriptor)
      _ -> :revoked
    end
  catch
    # Keep adapter exceptions, exit reasons and private values out of task reports.
    _, _ -> {:error, :failed}
  end

  defp authorize(caller, operation_id, version, input) do
    case resolve(caller, operation_id) do
      {:ok, %{contract_version: ^version} = descriptor, module, bindings} ->
        cond do
          not Schema.accepts?(descriptor.input_schema, input) -> {:error, :invalid_input}
          Map.take(input, descriptor.resource_fields) in bindings -> {:ok, descriptor, module}
          true -> {:error, :unavailable}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp resolve(caller, id) when is_binary(id) and byte_size(id) <= 128 do
    with {:ok, {descriptor, module}} <- Registry.resolve(id),
         [_ | _] = bindings <- Policy.bindings(caller, descriptor) do
      {:ok, descriptor, module, bindings}
    else
      _ -> {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp resolve(_, _), do: {:error, :unavailable}

  defp validate_result({:ok, result}, descriptor) do
    if Schema.accepts?(descriptor.result_schema, result),
      do: {:ok, result},
      else: {:error, :failed}
  end

  defp validate_result({:error, code}, descriptor) do
    if code in descriptor.failure_codes, do: {:error, code}, else: {:error, :failed}
  end

  defp validate_result(_, _), do: {:error, :failed}
end
