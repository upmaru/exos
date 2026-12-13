defmodule ExOS.Inspection.Proc do
  @moduledoc false

  @paths %{
    cpu: "stat",
    memory: "meminfo",
    uptime: "uptime",
    disk: "diskstats",
    network: "net/dev"
  }
  @max_bytes 262_144
  @max_integer 9_007_199_254_740_991

  # Procfs files commonly report a size of zero. Limit the bytes actually
  # read and never parse a truncated prefix as a complete device list.
  def read(source, root \\ "/proc") do
    start = System.monotonic_time(:microsecond)

    bytes =
      root
      |> Path.join(Map.fetch!(@paths, source))
      |> File.stream!(16_384, [:raw])
      |> Enum.reduce_while(<<>>, &append/2)

    case bytes do
      :unavailable -> :unavailable
      data -> {div(start + System.monotonic_time(:microsecond), 2), data}
    end
  rescue
    _ in [File.Error, IO.StreamError] -> :unavailable
  end

  defp append(chunk, data) when byte_size(chunk) + byte_size(data) <= @max_bytes,
    do: {:cont, data <> chunk}

  defp append(_, _), do: {:halt, :unavailable}

  def measure(source, first, last) do
    fields = measurements(source, first, last)
    if Enum.all?(fields, fn {_, n} -> n in 0..@max_integer end), do: fields, else: :unavailable
  catch
    :unavailable -> :unavailable
  end

  defp measurements(:memory, _, {_, data}) when is_binary(data) do
    fields =
      for line <- lines(data),
          [name, value, "kB"] <- [String.split(line)],
          name in ["MemTotal:", "MemAvailable:"],
          do: {name, counter(value) * 1024}

    with [{"MemAvailable:", available}, {"MemTotal:", total}] <- Enum.sort(fields),
         true <- total > 0 and available <= total do
      %{
        "memory_total_bytes" => total,
        "memory_available_bytes" => available,
        "memory_used_bytes" => total - available
      }
    else
      _ -> throw(:unavailable)
    end
  end

  defp measurements(:uptime, _, {_, data}) when is_binary(data) do
    case Regex.run(~r/\A([0-9]+)\.([0-9]{2})\s/, data) do
      [_, seconds, hundredths] ->
        %{"uptime_ms" => counter(seconds) * 1000 + counter(hundredths) * 10}

      _ ->
        throw(:unavailable)
    end
  end

  defp measurements(source, {start, a}, {finish, b})
       when is_binary(a) and is_binary(b) and finish > start do
    interval = finish - start
    rates(source, a, b, interval) |> Map.put("#{source}_interval_us", interval)
  end

  defp measurements(_, _, _), do: throw(:unavailable)

  defp rates(:cpu, a, b, _) do
    ticks = Enum.zip_with(cpu(a), cpu(b), &delta/2)
    total = Enum.sum(ticks)
    if total == 0, do: throw(:unavailable)
    busy = total - Enum.at(ticks, 3) - Enum.at(ticks, 4)
    %{"cpu_busy_basis_points" => div(busy * 10_000, total)}
  end

  defp rates(:disk, a, b, interval) do
    busiest_ms = changes(disks(a), disks(b)) |> Enum.max()
    %{"disk_peak_busy_basis_points" => min(10_000, div(busiest_ms * 10_000_000, interval))}
  end

  defp rates(:network, a, b, interval) do
    {rx, tx} = changes(network(a), network(b)) |> Enum.unzip()

    %{
      "network_rx_bytes_per_second" => div(Enum.sum(rx) * 1_000_000, interval),
      "network_tx_bytes_per_second" => div(Enum.sum(tx) * 1_000_000, interval)
    }
  end

  # The aggregate line already includes guest ticks in user and nice.
  defp cpu(data) do
    case data |> :binary.split("\n") |> hd() |> String.split() |> Enum.take(9) do
      ["cpu" | fields] when length(fields) == 8 -> Enum.map(fields, &counter/1)
      _ -> throw(:unavailable)
    end
  end

  defp disks(data) do
    Enum.reduce(lines(data), %{}, fn line, acc ->
      case String.split(line) do
        [major, minor, name | fields] when length(fields) >= 11 ->
          key = {counter(major), counter(minor), name}
          put_unique(acc, key, counter(Enum.at(fields, 9)))

        _ ->
          throw(:unavailable)
      end
    end)
  end

  defp network(data) do
    case lines(data) do
      ["Inter-|" <> _, " face |" <> _ | rows] -> Enum.reduce(rows, %{}, &interface/2)
      _ -> throw(:unavailable)
    end
  end

  defp interface(line, acc) do
    case :binary.split(String.trim_leading(line), ":") do
      ["lo", _] ->
        acc

      [name, counters] when name != "" ->
        fields = String.split(counters)
        if length(fields) != 16, do: throw(:unavailable)
        put_unique(acc, name, {counter(hd(fields)), counter(Enum.at(fields, 8))})

      _ ->
        throw(:unavailable)
    end
  end

  defp put_unique(map, key, value) do
    if Map.has_key?(map, key), do: throw(:unavailable)
    Map.put(map, key, value)
  end

  # Subtract before aggregating. A new interface or a reset on one device
  # must not masquerade as traffic on another.
  defp changes(a, b) when map_size(a) > 0 and map_size(a) == map_size(b) do
    for {key, value} <- a, do: delta(value, b[key])
  end

  defp changes(_, _), do: throw(:unavailable)

  defp delta({rx, tx}, {rx2, tx2}), do: {delta(rx, rx2), delta(tx, tx2)}
  defp delta(a, b) when is_integer(b) and b >= a, do: b - a
  defp delta(_, _), do: throw(:unavailable)

  defp lines(data), do: String.split(data, "\n", trim: true)

  defp counter(bytes) when byte_size(bytes) in 1..20 do
    if not Regex.match?(~r/\A[0-9]+\z/, bytes), do: throw(:unavailable)
    value = String.to_integer(bytes)
    if value >= 18_446_744_073_709_551_616, do: throw(:unavailable)
    value
  end

  defp counter(_), do: throw(:unavailable)
end
