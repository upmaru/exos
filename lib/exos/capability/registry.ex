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
  def descriptors, do: elem(snapshot(nil), 1)

  @doc "Returns public contracts only when the registry has changed since the given revision."
  def snapshot(revision), do: GenServer.call(__MODULE__, {:snapshot, revision})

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
  def init(state), do: {:ok, {make_ref(), state}}

  @impl true
  def handle_call(
        {:register, %{operation_id: id} = descriptor, module},
        _from,
        {_, entries} = state
      ) do
    if Map.has_key?(entries, id) do
      {:reply, {:error, :duplicate_operation}, state}
    else
      {:reply, :ok, {make_ref(), Map.put(entries, id, {descriptor, module})}}
    end
  end

  def handle_call({:withdraw, id}, _from, {_, entries} = state) do
    if Map.has_key?(entries, id),
      do: {:reply, :ok, {make_ref(), Map.delete(entries, id)}},
      else: {:reply, :ok, state}
  end

  def handle_call({:resolve, id}, _from, {_, entries} = state),
    do: {:reply, Map.fetch(entries, id), state}

  def handle_call({:snapshot, revision}, _from, {revision, _} = state),
    do: {:reply, :unchanged, state}

  def handle_call({:snapshot, _}, _from, {revision, entries} = state) do
    descriptors = Enum.map(entries, fn {_, {descriptor, _}} -> descriptor end)
    {:reply, {revision, descriptors}, state}
  end
end
