defmodule ExOS.Providers.Usage do
  @moduledoc """
  A read of the namespace totals for one verified provider registration. The age
  starts before the request, so waiting for the provider counts too. This is a
  snapshot for one check. Admission must fetch again after an approval.
  """

  alias ExOS.Policy.Document
  alias ExOS.Providers.{Client, Writes}

  @lifetime 10_000
  @limits ~w(cpu memory_bytes disk_bytes)
  @counts @limits ++ ~w(instances running memory_running_bytes unlimited)
  @max_integer 9_007_199_254_740_991

  @enforce_keys [:write, :started_at, :report]
  @derive {Inspect, only: [:started_at]}
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{write: Writes.t(), started_at: integer(), report: map()}

  @doc "Fetch once, outside the journal writer. Neither errors nor reports go to the caller's agent."
  @spec fetch(Writes.t(), pos_integer()) :: {:ok, t()} | :unavailable
  def fetch(%Writes{} = write, timeout) when is_integer(timeout) and timeout > 0 do
    with true <- current?(write),
         started = System.monotonic_time(:millisecond),
         {:ok, report} <- Client.usage(write.binding, write.contract, min(timeout, @lifetime)),
         true <- valid?(report),
         true <- current?(write),
         true <- fresh?(started, System.monotonic_time(:millisecond)) do
      {:ok, %__MODULE__{write: write, started_at: started, report: report}}
    else
      _ -> :unavailable
    end
  end

  def fetch(_, _), do: :unavailable

  @doc """
  Extract the report only at the point of use, after any provider call. Check
  registration and age again. All namespaces counted by the current baseline
  must be present, including those with no instances.
  """
  @spec for_write(t() | nil, Writes.t(), [String.t()]) :: {:ok, map()} | :unavailable
  def for_write(
        %__MODULE__{write: write, report: report, started_at: started},
        write,
        [_ | _] = names
      ) do
    if valid?(report) and Enum.all?(names, &Map.has_key?(report["namespaces"], &1)) and
         current?(write) and
         fresh?(started, System.monotonic_time(:millisecond)) do
      {:ok, report}
    else
      :unavailable
    end
  end

  def for_write(_, _, _), do: :unavailable

  @doc false
  def fresh?(started, now) when is_integer(started) and is_integer(now),
    do: started <= now and now - started < @lifetime

  def fresh?(_, _), do: false

  @doc "Whether an instance plan states exactly the counters that contribute to usage."
  @spec amounts?(map()) :: boolean()
  def amounts?(limits), do: counters?(limits, @limits)

  # Use the exact write, including its socket and replay guard. A new registration
  # with the same operation ID is not the one that answered.
  defp current?(%Writes{binding: binding, contract: contract} = write) do
    match?({:ok, {_, ^write}}, Writes.resolve(binding.target, contract.operation_id))
  end

  @doc "Read one namespace from a complete report for the comparison."
  @spec readings(map(), String.t()) :: {:ok, map(), map() | nil} | :unavailable
  def readings(report, name) do
    if valid?(report) and Map.has_key?(report["namespaces"], name),
      do: {:ok, report["namespaces"][name], report["free"]},
      else: :unavailable
  end

  defp valid?(%{"namespaces" => namespaces, "free" => free} = report)
       when map_size(report) == 2 and map_size(namespaces) > 0 do
    (is_nil(free) or counters?(free, ~w(memory_bytes disk_bytes))) and
      Enum.all?(namespaces, &usage?/1)
  end

  defp valid?(_), do: false

  defp usage?({name, use}) do
    Document.value?(:namespaces, name) and counters?(use, @counts) and
      use["running"] <= use["instances"] and use["unlimited"] <= use["instances"] and
      consistent?(use)
  end

  # Only bounded instances contribute, each with at least one unit of each limit.
  defp consistent?(use) do
    bounded = use["instances"] - use["unlimited"]
    running = use["memory_running_bytes"]
    stopped = use["memory_bytes"] - running

    with true <- Enum.all?(@limits, &total?(use[&1], bounded)),
         {least_up, most_up} <- contributors(use["running"], running),
         {least_down, most_down} <- contributors(use["instances"] - use["running"], stopped) do
      least_up + least_down <= bounded and bounded <= most_up + most_down
    else
      _ -> false
    end
  end

  defp total?(amount, 0), do: amount == 0
  defp total?(amount, bounded), do: amount >= bounded

  # The report doesn't say which unlimited instances are running. The two sums
  # must still admit a split of the bounded ones into running and stopped.
  defp contributors(_, 0), do: {0, 0}
  defp contributors(count, bytes) when count > 0 and bytes > 0, do: {1, min(count, bytes)}
  defp contributors(_, _), do: :invalid

  defp counters?(values, names) when is_map(values) do
    map_size(values) == length(names) and
      Enum.all?(names, fn name -> is_integer(values[name]) and values[name] in 0..@max_integer end)
  end

  defp counters?(_, _), do: false
end
