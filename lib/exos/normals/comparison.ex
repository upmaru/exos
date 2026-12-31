defmodule ExOS.Normals.Comparison do
  @moduledoc """
  What differs between a resolved instance plan and the active normal.
  This is evidence for a person. It grants no permission and reserves no resources.
  """

  alias ExOS.Normals.Document
  alias ExOS.Policy.Request

  @lists ~w(images instance_types profiles networks config_keys device_types)
  @limits ~w(cpu memory_bytes disk_bytes)
  @totals ["instances" | @limits]
  @counts @totals ++ ~w(running memory_running_bytes unlimited)
  @max_integer 9_007_199_254_740_991

  @doc "The key of the normal, from the verified caller and the resolved plan."
  @spec key(Request.t()) :: Document.key()
  def key(request) do
    Map.new(
      ~w(gateway principal target namespace operation)a,
      &{Atom.to_string(&1), Map.fetch!(request, &1)}
    )
  end

  @doc """
  Compare with a checked active document, or nil if none exists. The usage report
  and the free-space floors must be for this target. An incomplete comparison is
  never presented as a match.
  """
  @spec compare(Request.t(), map(), Document.t() | nil, map(), map()) ::
          {:ok, map()} | :unavailable
  def compare(request, preview, normal, report, room) do
    with true <- Request.plan?(Map.take(request, Request.plan_fields())),
         true <- matching?(normal, key(request)),
         {:ok, use, free} <- readings(report, request.namespace),
         {:ok, asked} <- amounts(request, use),
         {:ok, hidden} <- hidden?(request, preview),
         {:ok, low} <- low_space(request, room, free) do
      {:ok, compare_limits(normal, asked, use, request, hidden, low)}
    else
      _ -> :unavailable
    end
  end

  defp matching?(nil, _), do: true

  defp matching?(normal, key) do
    match?({:ok, _}, Document.check(normal, [])) and Map.take(normal, Map.keys(key)) == key
  end

  defp readings(%{"namespaces" => namespaces, "free" => free} = report, name)
       when map_size(report) == 2 and is_map_key(namespaces, name) do
    if Enum.all?(namespaces, &usage?/1) do
      {:ok, namespaces[name], free}
    end
  end

  defp readings(_, _), do: :unavailable

  defp usage?({name, use}) do
    ExOS.Policy.Document.value?(:namespaces, name) and counters?(use, @counts) and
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

  defp amounts(%{image: %{remote: remote, fingerprint: id}} = request, use) do
    instance = %{
      "images" => [%{"remote" => remote, "fingerprint" => id}],
      "instance_types" => [request.instance_type],
      "profiles" => Enum.uniq(request.profiles),
      "networks" => Enum.uniq(request.networks),
      "config_keys" => Enum.uniq(Enum.map(request.config, & &1.key)),
      "device_types" => Enum.uniq(Enum.map(request.devices, & &1.type)),
      "limits" => request.limits
    }

    if counters?(request.limits, @limits) do
      increment = Map.put(request.limits, "instances", 1)
      total = Map.new(increment, fn {name, n} -> {name, n + use[name]} end)
      asked = %{"instance" => instance, "namespace_total" => total}

      with {:ok, _} <- Document.check(Document.new(key(request), 1, asked), []), do: {:ok, asked}
    end
  end

  defp amounts(_, _), do: :unavailable

  # The provider names the omitted fields in its own part of the preview.
  # Neither the values nor the path of a host device belong in the comparison.
  defp hidden?(request, %{
         "config" => shown,
         "devices" => devices,
         "omitted" => %{"config" => keys, "devices" => options}
       })
       when is_map(shown) and is_map(devices) and is_list(keys) and is_map(options) do
    if Enum.all?(Map.values(shown), &is_binary/1) and
         Enum.sort(Map.keys(shown) ++ keys) == Enum.sort(Enum.map(request.config, & &1.key)) and
         devices?(request.devices, devices, options) do
      {:ok, keys != [] or Enum.any?(options, fn {_, names} -> names != [] end)}
    end
  end

  defp hidden?(_, _), do: :unavailable

  defp devices?(requested, devices, options) do
    types = for {_, %{"type" => type}} <- devices, do: type

    length(types) == map_size(devices) and
      Enum.sort(types) == Enum.sort(Enum.map(requested, & &1.type)) and
      Enum.all?(options, fn {name, names} ->
        Map.has_key?(devices, name) and is_list(names) and Enum.all?(names, &is_binary/1)
      end)
  end

  defp low_space(
         %{target: target, limits: limits},
         %{target: target, keep_free_memory_bytes: memory, keep_free_disk_bytes: disk},
         free
       )
       when is_integer(memory) and memory > 0 and is_integer(disk) and disk > 0 do
    if is_nil(free) or counters?(free, ~w(memory_bytes disk_bytes)) do
      reasons =
        for {field, keep, reason} <- [
              {"memory_bytes", memory, "low_memory"},
              {"disk_bytes", disk, "low_disk"}
            ],
            is_nil(free) or free[field] - limits[field] < keep,
            do: reason

      {:ok, reasons}
    end
  end

  defp low_space(_, _, _), do: :unavailable

  defp compare_limits(normal, asked, use, request, hidden, low) do
    differences = if normal, do: differences(normal, asked), else: []
    restricted = Request.restricted(request) != []
    unlimited = use["unlimited"] > 0

    reasons =
      for {reason, true} <- [
            {"no_normal", is_nil(normal)},
            {"above_normal", differences != []},
            {"restricted", restricted},
            {"hidden_value", hidden},
            {"unlimited_instance", unlimited}
          ],
          do: reason

    %{
      "normal" =>
        normal && %{"revision" => normal["revision"], "digest" => Document.digest(normal)},
      "inside" => normal != nil and differences == [] and not unlimited,
      "asks_because" => why(reasons ++ low),
      "differs" => differences,
      "use" => Map.take(use, @totals),
      "suggested" =>
        unless(restricted or hidden or unlimited, do: suggest(normal, asked, key(request)))
    }
  end

  # Automatic approval is off. Name the switch only when it alone caused the question.
  defp why([]), do: ["automatic_off"]
  defp why(reasons), do: reasons

  defp differences(normal, asked) do
    for path <- paths(),
        limit = get_in(normal, path),
        value = get_in(asked, path),
        exceeds?(value, limit),
        do: %{"field" => Enum.join(path, "."), "normal" => limit, "request" => value}
  end

  defp paths do
    Enum.map(@lists, &["instance", &1]) ++
      Enum.map(@limits, &["instance", "limits", &1]) ++
      Enum.map(@totals, &["namespace_total", &1])
  end

  defp exceeds?(values, allowed) when is_list(values), do: values -- allowed != []
  defp exceeds?(n, limit), do: n > limit

  defp suggest(nil, asked, _), do: asked

  defp suggest(normal, asked, key) do
    union =
      Enum.reduce(paths(), asked, fn path, acc ->
        previous = get_in(normal, path)
        update_in(acc, path, &cover(previous, &1))
      end)

    # Two individually valid lists can be too long together. Never truncate them.
    case Document.check(Document.new(key, normal["revision"] + 1, union), []) do
      {:ok, _} -> union
      _ -> nil
    end
  end

  defp cover(previous, current) when is_list(previous), do: Enum.uniq(previous ++ current)
  defp cover(previous, current), do: max(previous, current)
end
