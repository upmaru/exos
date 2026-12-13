defmodule ExOS.Dispatcher do
  @moduledoc """
  Transport-independent entry point for trusted adapters. The host authenticates
  the caller and supplies its identity and scopes separately from operation input.
  Discovery never grants permission to invoke a capability.
  """

  alias ExOS.Capability.{Registry, Schema}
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
             %{correlation_id: UUIDv7.t(), code: ExOS.Capability.failure() | :invalid_input}}

  @spec describe(caller(), String.t()) ::
          {:ok, ExOS.Capability.descriptor()} | {:error, :unavailable}
  def describe(caller, operation_id) do
    with {:ok, descriptor, _module} <- resolve(caller, operation_id), do: {:ok, descriptor}
  end

  @spec dispatch(caller(), String.t(), String.t(), map()) :: outcome()
  def dispatch(caller, operation_id, version, input) do
    id = UUIDv7.generate()

    case run(fn -> invoke(caller, operation_id, version, input, id) end) do
      {:ok, result} -> {:ok, %{correlation_id: id, result: result}}
      {:error, code} -> {:error, %{correlation_id: id, code: code}}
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

  defp invoke(caller, operation_id, version, input, id) do
    with {:ok, %{contract_version: ^version} = descriptor, module} <-
           resolve(caller, operation_id),
         true <- Schema.accepts?(descriptor.input_schema, input) do
      context =
        caller |> Map.take([:gateway, :principal, :target]) |> Map.put(:correlation_id, id)

      validate_result(module.execute(context, input), descriptor)
    else
      false -> {:error, :invalid_input}
      _ -> {:error, :unavailable}
    end
  catch
    # Keep adapter exceptions, exit reasons and private values out of task reports.
    _, _ -> {:error, :failed}
  end

  defp resolve(caller, id) when is_binary(id) and byte_size(id) <= 128 do
    with {:ok, {descriptor, module}} <- Registry.resolve(id),
         true <- authorized?(caller, descriptor) do
      {:ok, descriptor, module}
    else
      _ -> {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp resolve(_, _), do: {:error, :unavailable}

  defp authorized?(
         %{gateway: gateway, principal: principal, target: target, scopes: scopes},
         descriptor
       )
       when length(scopes) in 1..64 do
    key = {gateway, principal, target, descriptor.operation_id, descriptor.contract_version}
    grants = Application.get_env(:exos, __MODULE__, %{})

    with true <- Enum.all?([gateway, principal, target], &identity?/1),
         %{^key => allowed} when length(allowed) in 1..64 <- grants do
      Enum.all?(descriptor.permissions, &(&1 in allowed and &1 in scopes))
    else
      _ -> false
    end
  end

  defp authorized?(_, _), do: false

  defp identity?(id),
    do: is_binary(id) and byte_size(id) in 1..256 and String.valid?(id) and String.trim(id) != ""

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
