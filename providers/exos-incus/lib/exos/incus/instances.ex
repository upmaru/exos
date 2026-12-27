defmodule ExOS.Incus.Instances do
  @moduledoc """
  What agents see of the instances in a project.

  An instance's configuration can hold passwords, and an agent passes what it reads to
  its model. So only the values listed here leave the provider. Everything else is named
  in the instance's `omitted`, also what a later Incus adds.
  """
  alias ExOS.Incus.Backend

  # The largest result, as JSON. The provider protocol allows no more.
  @max_bytes 262_144

  # Keys of `config` and `expanded_config` that begin like this.
  @config ~w(boot. image. limits. security.)

  # Keys of an entry in `devices` and `expanded_devices`.
  @device ~w(type name path pool size readonly network nictype parent hwaddr ipv4.address
             ipv6.address listen connect)

  # Fields of an instance that hold no configuration.
  @fields ~w(architecture created_at description disk_only ephemeral last_used_at location
             name profiles project restore stateful status status_code type)

  @doc "The configuration keys, by their beginning, and device options with their values."
  def returned, do: {@config, @device}

  @doc "The largest result of a read in bytes."
  def max_bytes, do: @max_bytes

  @doc "Runs one read with a client that is bound to the project."
  @spec read(String.t(), Opsmaru.Incus.t(), map()) ::
          {:ok, map()} | {:error, Backend.refusal()}
  # In a path these would name something else than an instance.
  def read(_, _, %{"name" => name}) when name in [".", ".."],
    do: {:error, %{kind: "not_found", message: "this is not the name of an instance"}}

  def read("incus_instance_list", client, input) do
    arguments = %{"instance_type" => Map.get(input, "type", "")}

    with {:ok, models} <- Backend.get(client, "GetInstances", arguments),
         do: {:ok, list(models, Map.get(input, "limit", 100))}
  end

  def read("incus_instance_get", client, %{"name" => name}) do
    with {:ok, model} <- Backend.get(client, "GetInstance", %{"name" => name}),
         do: {:ok, %{"item" => shown(model.data)}}
  end

  def read("incus_instance_state_get", client, %{"name" => name}) do
    with {:ok, model} <- Backend.get(client, "GetInstanceState", %{"name" => name}),
         do: {:ok, %{"item" => model.data}}
  end

  # The first instances in Incus's order, as many as `limit` and the size allow. If not
  # even one fits, it is returned all the same, and the SDK refuses it as too large.
  defp list(models, limit) do
    count = length(models)
    empty = %{"items" => [], "count" => count, "truncated" => false}
    items = models |> Enum.take(limit) |> Enum.map(&shown(&1.data))

    # One byte more for the comma before each item but the first.
    {fitting, _} =
      Enum.flat_map_reduce(items, bytes(empty) - 1, fn item, size ->
        size = size + bytes(item) + 1
        if size <= @max_bytes, do: {[item], size}, else: {:halt, size}
      end)

    kept = if fitting == [], do: Enum.take(items, 1), else: fitting
    %{empty | "items" => kept, "truncated" => length(kept) < count}
  end

  defp bytes(value), do: value |> Jason.encode_to_iodata!() |> IO.iodata_length()

  defp shown(instance) do
    {fields, rest} = Map.split(instance, @fields)

    {shown, omitted} =
      Enum.reduce(rest, {fields, %{}}, fn {field, value}, {shown, omitted} ->
        case part(field, value) do
          {kept, names} when names in [[], %{}] -> {Map.put(shown, field, kept), omitted}
          {kept, names} -> {Map.put(shown, field, kept), Map.put(omitted, field, names)}
          :unknown -> {shown, Map.update(omitted, "fields", [field], &[field | &1])}
        end
      end)

    Map.put(shown, "omitted", omitted)
  end

  # The values of one part of an instance that are shown, and the names of the others.
  defp part(field, values) when field in ["config", "expanded_config"],
    do: split(values || %{}, &String.starts_with?(&1, @config))

  defp part(field, devices) when field in ["devices", "expanded_devices"] do
    Enum.reduce(devices || %{}, {%{}, %{}}, fn {name, options}, {shown, omitted} ->
      {kept, names} = split(options || %{}, &(&1 in @device))
      omitted = if names == [], do: omitted, else: Map.put(omitted, name, names)
      {Map.put(shown, name, kept), omitted}
    end)
  end

  defp part(_, _), do: :unknown

  defp split(values, known?) do
    {kept, rest} =
      Map.split_with(values, fn {key, value} -> known?.(key) and is_binary(value) end)

    {kept, rest |> Map.keys() |> Enum.sort()}
  end
end
