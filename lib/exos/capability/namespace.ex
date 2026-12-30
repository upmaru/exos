defmodule ExOS.Capability.Namespace do
  @moduledoc """
  Which namespace the journal entries about a call belong to. The contract of its operation
  names the field of the input, and nothing else is ever read for it.

  Every function gives a name, `nil` for none, or `:unknown`, as `ExOS.Journal.Namespace`
  takes them. What is about something recorded has the namespace of its first entry.
  """
  alias ExOS.{Capability, Policy, Providers, Repo}
  alias ExOS.Capability.Registry
  alias ExOS.Executions.Execution
  alias ExOS.Journal.Namespace
  alias ExOS.Policy.Store

  @type t :: String.t() | nil | :unknown

  @doc "The namespace that an input names under this contract."
  @spec of(%{:namespace_field => String.t() | nil, optional(any()) => any()}, term()) :: t()
  def of(%{namespace_field: nil}, _), do: nil

  def of(%{namespace_field: field}, input) do
    with %{^field => name} <- input,
         true <- Namespace.name?(name),
         do: name,
         else: (_ -> :unknown)
  end

  @doc "The same for an operation of the target. ExOS knows nothing about one without a contract."
  @spec named(String.t() | nil, term(), term()) :: t()
  def named(target, operation_id, input) do
    case contract(target, operation_id) do
      {:ok, contract} -> of(contract, input)
      :error -> :unknown
    end
  end

  @doc """
  The same for a call that is refused before anything is recorded. A name counts only if the
  active policy opens it to a principal on the target. Otherwise the caller could write any
  text into the journal.
  """
  @spec refused(String.t() | nil, term(), term()) :: t()
  def refused(target, operation_id, input) do
    with name when is_binary(name) <- named(target, operation_id, input),
         do: if(open?(target, name), do: name, else: :unknown)
  end

  defp open?(target, name) do
    case Store.current() do
      {:ok, policy} -> Policy.open?(policy, target, name, System.os_time(:millisecond))
      _ -> false
    end
  end

  @doc "The namespace of an execution on the target, or `:error` if there is none."
  @spec recorded(String.t() | nil, term()) :: {:ok, String.t() | nil} | :error
  def recorded(target, id) when is_binary(target) and is_binary(id) do
    case Repo.get_by(Execution, id: id, target: target) do
      nil -> :error
      execution -> {:ok, execution.namespace}
    end
  rescue
    # Without the database the entry cannot be written either.
    _ -> :error
  end

  def recorded(_, _), do: :error

  defp contract(target, id) when is_binary(id) and byte_size(id) <= 128 do
    if Capability.operation_id?(id), do: core(target, id), else: provided(target, id)
  catch
    :exit, _ -> :error
  end

  defp contract(_, _), do: :error

  defp core(target, id) do
    with {:ok, {descriptor, _}} <- Registry.definition(id, target), do: {:ok, descriptor}
  end

  defp provided(target, id) do
    case Providers.resolve(target, id) do
      {:ok, _, contract} -> {:ok, contract}
      _ -> :error
    end
  end
end
