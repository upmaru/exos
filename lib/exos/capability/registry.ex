defmodule ExOS.Capability.Registry do
  @moduledoc """
  Live host registrations. Starts empty and fails closed on restart.
  Only trusted host code should install or withdraw implementations.
  """

  use GenServer

  alias ExOS.Capability

  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def register(module) do
    with {:ok, descriptor} <- describe(module) do
      GenServer.call(__MODULE__, {:register, descriptor, module})
    end
  end

  def withdraw(operation_id), do: GenServer.call(__MODULE__, {:withdraw, operation_id})

  @doc false
  def resolve(operation_id), do: GenServer.call(__MODULE__, {:resolve, operation_id})

  @doc false
  def descriptors, do: GenServer.call(__MODULE__, :descriptors)

  # Run adapter code outside the registry process. A bad callback cannot take
  # down the live set or block lookups during registration.
  defp describe(module) do
    with true <- is_atom(module) and Code.ensure_loaded?(module),
         true <- function_exported?(module, :execute, 2),
         descriptor <- module.descriptor(),
         true <- Capability.valid?(descriptor) do
      {:ok, descriptor}
    else
      _ -> {:error, :invalid_capability}
    end
  catch
    _, _ -> {:error, :invalid_capability}
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:register, %{operation_id: id} = descriptor, module}, _from, state) do
    if Map.has_key?(state, id) do
      {:reply, {:error, :duplicate_operation}, state}
    else
      {:reply, :ok, Map.put(state, id, {descriptor, module})}
    end
  end

  def handle_call({:withdraw, id}, _from, state), do: {:reply, :ok, Map.delete(state, id)}

  def handle_call({:resolve, id}, _from, state), do: {:reply, Map.fetch(state, id), state}

  def handle_call(:descriptors, _from, state) do
    {:reply, Enum.map(state, fn {_, {descriptor, _}} -> descriptor end), state}
  end
end
