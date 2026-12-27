defmodule ExOS.Providers.Schema do
  @moduledoc """
  The JSON Schemas of provider contracts, compiled once and checked within limits.

  ExOS's own capabilities use `ExOS.Capability.Schema`, which accepts far less.

    * A schema is limited in size, nesting and the length of its patterns. It may refer
      only to itself, so checking a value never loads anything.
    * References can still form a loop, and a pattern can need very long. So every check
      also has a limit on its time and memory. A check that reaches it has failed.
    * Nothing here returns or logs a value, or what the validator says about it.
  """

  @max_bytes 65_536
  @max_depth 32
  @max_pattern 256
  @draft "https://json-schema.org/draft/2020-12/schema"

  @max_ms 1_000
  @max_heap_words 8_388_608

  @opaque t :: JSONSchex.Types.Schema.t()

  @doc "Compiles a schema that keeps the limits."
  @spec compile(map()) :: {:ok, t()} | :error
  def compile(schema) do
    checked = fn ->
      within?(schema, @max_depth) and size(schema) <= @max_bytes and
        JSONSchex.compile(schema, draft: "draft2020_12")
    end

    case limited(checked) do
      {:ok, {:ok, compiled}} -> {:ok, compiled}
      _ -> :error
    end
  end

  @doc "Whether a value fits a compiled schema and has at most `max` bytes as JSON."
  @spec accepts?(t(), term(), pos_integer()) :: boolean()
  def accepts?(schema, value, max),
    do: limited(fn -> size(value) <= max and JSONSchex.validate(schema, value) end) == {:ok, :ok}

  # Anything that is not JSON is larger than every limit, as an atom is larger than a number.
  defp size(value) do
    case Jason.encode(value) do
      {:ok, json} -> byte_size(json)
      _ -> :infinity
    end
  end

  # Does not ask where a keyword stands. So it also refuses an example that looks like one.
  defp within?(_, 0), do: false

  defp within?(%{} = schema, depth) do
    Enum.all?(schema, fn {key, value} -> keyword?(key, value) and within?(value, depth - 1) end)
  end

  defp within?(list, depth) when is_list(list), do: Enum.all?(list, &within?(&1, depth - 1))
  defp within?(_, _), do: true

  defp keyword?(key, "#" <> _) when key in ["$ref", "$dynamicRef"], do: true
  defp keyword?("$schema", @draft), do: true

  # A schema with an ID could give a local reference another meaning.
  defp keyword?(key, value) when key in ["$ref", "$dynamicRef", "$schema", "$id"],
    do: not is_binary(value)

  defp keyword?("pattern", pattern) when is_binary(pattern), do: pattern?(pattern)

  defp keyword?("patternProperties", %{} = patterns),
    do: Enum.all?(Map.keys(patterns), &pattern?/1)

  defp keyword?(_, _), do: true

  defp pattern?(pattern), do: byte_size(pattern) <= @max_pattern

  # Runs `fun` in a process that ends at the limits, even if the caller is gone by then.
  defp limited(fun) do
    caller = self()
    ref = make_ref()

    # An error would be logged with the value, so it must not leave the process.
    work = fn ->
      {:ok, _} = :timer.kill_after(@max_ms)

      result =
        try do
          {:ok, fun.()}
        catch
          _, _ -> :error
        end

      send(caller, {ref, result})
    end

    memory = %{size: @max_heap_words, kill: true, error_logger: false}
    {_, monitor} = :erlang.spawn_opt(work, [:monitor, max_heap_size: memory])

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _, _} ->
        :error
    end
  end
end
