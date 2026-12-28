defmodule ExOS.Incus.Preview do
  @moduledoc """
  What a person sees of a create before they approve it.

  It has the config and devices that the instance will get, with those of its profiles.
  The values follow the list in `ExOS.Incus.Values`. The path of a host directory or
  device is shown as well, because the deployment policy judges it. The digest of the plan
  covers everything, also what the preview only names.
  """
  alias ExOS.Incus.Values

  @doc "The preview of a plan of `Opsmaru.Incus.Operations.InstancePlan` with its effects."
  @spec create(plan :: map(), effects :: map()) :: map()
  def create(plan, effects) do
    {config, devices} = expanded(plan)
    {shown_config, hidden_config} = Values.config(config)
    {shown_devices, hidden_devices} = Values.devices(devices, host_sources(effects, devices))

    plan
    |> Map.take(~w(project name description type start ephemeral))
    |> Map.merge(Map.take(effects, ~w(image profiles networks)))
    |> Map.merge(%{
      "config" => shown_config,
      "devices" => shown_devices,
      "restricted" => %{
        "config" => restricted(effects["config"], "key"),
        "devices" => restricted(effects["devices"], "name")
      },
      "omitted" => %{"config" => hidden_config, "devices" => hidden_devices}
    })
  end

  # As `InstancePlan` expands the plan for Incus: profiles in their order, then the
  # instance's own settings. A device replaces one of the same name whole. An empty value
  # is not sent and overrides nothing.
  defp expanded(plan) do
    layers = plan["profiles"] ++ [plan]

    {merged(layers, &filled(&1["config"])),
     merged(layers, fn layer ->
       Map.new(layer["devices"], fn {name, options} -> {name, filled(options)} end)
     end)}
  end

  defp merged(layers, part), do: Enum.reduce(layers, %{}, &Map.merge(&2, part.(&1)))
  defp filled(values), do: Map.reject(values, fn {_, value} -> value == "" end)

  # The other options that can hold a path on the host are in the list already. A source
  # that is no such path, such as a storage volume, stays hidden.
  defp host_sources(effects, devices) do
    for %{"name" => name, "host_path" => "" <> path} <- effects["devices"],
        devices[name]["source"] == path,
        into: %{},
        do: {name, ["source"]}
  end

  defp restricted(settings, name), do: for(%{"restricted" => true} = s <- settings, do: s[name])
end
