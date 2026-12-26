defmodule ExOS.PolicyContinuity do
  @moduledoc "Continuity evidence in memory, which no database snapshot rolls back."
  @behaviour ExOS.Policy.Continuity
  use Agent

  def start_link(_), do: Agent.start_link(fn -> {:none, nil} end)

  def held(pid), do: Agent.get(pid, &elem(&1, 0))
  def set(pid, evidence), do: Agent.update(pid, fn {_, failure} -> {evidence, failure} end)
  def fail(pid, failure), do: Agent.update(pid, fn {held, _} -> {held, failure} end)

  @impl true
  def read(pid) do
    case Agent.get(pid, & &1) do
      {_, :read} -> {:error, :offline}
      {_, :raise} -> raise "broken"
      {held, _} -> held
    end
  end

  @impl true
  def write(evidence, pid) do
    case Agent.get(pid, &elem(&1, 1)) do
      nil -> set(pid, {:ok, evidence})
      _ -> {:error, :offline}
    end
  end
end
