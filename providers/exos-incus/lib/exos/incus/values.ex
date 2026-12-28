defmodule ExOS.Incus.Values do
  @moduledoc """
  Which values of an instance's configuration leave the provider.

  Configuration can hold passwords, and it reaches models and the people who approve. So
  only the values listed here are shown. Every other key is named without its value, also
  one that a later Incus adds. Reads and the preview of a create both use this list.
  """

  # Keys of an instance's config that begin like this.
  @config ~w(boot. image. limits. security.)

  # Options of a device.
  @device ~w(type name path pool size readonly network nictype parent hwaddr ipv4.address
             ipv6.address listen connect)

  @doc "The configuration keys, by their beginning, and device options with their values."
  def shown, do: {@config, @device}

  @doc "The shown values of a config, and the names of the other keys."
  @spec config(map() | nil) :: {map(), [String.t()]}
  def config(values), do: split(values || %{}, &String.starts_with?(&1, @config))

  @doc """
  The shown options of each device, and the names of the others for each device that has
  any. `more` lists further options to show, by the name of the device.
  """
  @spec devices(map() | nil, %{String.t() => [String.t()]}) :: {map(), map()}
  def devices(devices, more \\ %{}) do
    Enum.reduce(devices || %{}, {%{}, %{}}, fn {name, options}, {shown, omitted} ->
      listed = @device ++ Map.get(more, name, [])
      {kept, names} = split(options || %{}, &(&1 in listed))
      omitted = if names == [], do: omitted, else: Map.put(omitted, name, names)
      {Map.put(shown, name, kept), omitted}
    end)
  end

  defp split(values, listed?) do
    {kept, rest} =
      Map.split_with(values, fn {key, value} -> listed?.(key) and is_binary(value) end)

    {kept, rest |> Map.keys() |> Enum.sort()}
  end
end
