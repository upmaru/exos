defmodule ExOS.Policy.Request do
  @moduledoc """
  What a prepared plan would do, in the terms policy is written in.

  Trusted code builds this from the verified caller and the provider's resolved
  plan, including everything its profiles expand to. Every field must be given, so
  a provider cannot leave one out by accident: use `nil` or an empty value for
  something the operation does not touch.

    * `namespace` is the part of the target that the operation acts in. Core gives the
      name no meaning. The contract declares which field of the input has it. For Incus it
      is `project`.
    * `scopes` are the caller's verified scopes and `required_scopes` those the
      operation declares.
    * `image` holds the full fingerprint and the remote name. An image already in
      the local store has the remote `"local"`.
    * `config` and `devices` carry the provider's `restricted` classification. Any
      value but `false` counts as restricted, and so does a device with a host path.
    * `plan_digest` is `nil` for a read by a provider. It has no plan, and so no approval.
    * `limits` states every amount the operation consumes. `nil` is unbounded, which
      no grant covers.
  """

  @caller_fields [:gateway, :principal, :scopes, :required_scopes, :target, :operation]
  @plan_fields [
    :plan_digest,
    :namespace,
    :image,
    :instance_type,
    :profiles,
    :networks,
    :config,
    :devices,
    :limits
  ]
  @fields @caller_fields ++ @plan_fields
  @enforce_keys @fields
  defstruct @fields

  @type t :: %__MODULE__{
          gateway: String.t(),
          principal: String.t(),
          scopes: [String.t()],
          required_scopes: [String.t(), ...],
          target: String.t(),
          operation: String.t(),
          plan_digest: String.t() | nil,
          namespace: String.t() | nil,
          image: %{remote: String.t(), fingerprint: String.t()} | nil,
          instance_type: String.t() | nil,
          profiles: [String.t()],
          networks: [String.t()],
          config: [%{key: String.t(), restricted: boolean()}],
          devices: [%{type: String.t(), host_path: String.t() | nil, restricted: boolean()}],
          limits: %{String.t() => pos_integer() | nil}
        }

  @doc "The fields that come from the provider's plan. The others describe the caller."
  @spec plan_fields() :: [atom()]
  def plan_fields, do: @plan_fields

  @doc "Whether `plan` has exactly the plan fields, each in the shape evaluation reads."
  @spec plan?(term()) :: boolean()
  def plan?(%{} = plan) when not is_struct(plan) do
    Enum.sort(Map.keys(plan)) == Enum.sort(@plan_fields) and
      Enum.all?(plan, fn {field, value} -> shape?(field, value) end)
  end

  def plan?(_), do: false

  defp shape?(:plan_digest, value),
    do: is_binary(value) and Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, value)

  defp shape?(field, value) when field in [:namespace, :instance_type], do: text_or_nil?(value)
  defp shape?(field, names) when field in [:profiles, :networks], do: all?(names, &is_binary/1)

  defp shape?(:config, items),
    do: all?(items, &match?(%{key: key, restricted: _} when is_binary(key), &1))

  defp shape?(:devices, items), do: all?(items, &device?/1)
  defp shape?(:image, nil), do: true

  defp shape?(:image, %{remote: remote, fingerprint: id}),
    do: is_binary(remote) and is_binary(id)

  defp shape?(:limits, %{} = limits) when not is_struct(limits),
    do: Enum.all?(limits, &limit?/1)

  defp shape?(_, _), do: false

  defp device?(%{type: type, host_path: path, restricted: _}),
    do: is_binary(type) and text_or_nil?(path)

  defp device?(_), do: false

  defp limit?({name, amount}), do: is_binary(name) and (is_nil(amount) or is_integer(amount))
  defp all?(values, check), do: is_list(values) and Enum.all?(values, check)
  defp text_or_nil?(value), do: is_nil(value) or is_binary(value)

  @doc "The settings that need an approval on top of a grant."
  @spec restricted(t()) :: [{:config_key | :device_type, String.t()}]
  def restricted(%__MODULE__{config: config, devices: devices}) do
    keys = for item <- config, item.restricted != false, do: {:config_key, item.key}

    types = for item <- devices, restricted?(item), do: {:device_type, item.type}
    Enum.uniq(keys ++ types)
  end

  @doc "Whether this device of a request needs an approval on top of a grant."
  @spec restricted?(map()) :: boolean()
  def restricted?(device), do: device.restricted != false or device.host_path != nil
end
