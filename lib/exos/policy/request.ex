defmodule ExOS.Policy.Request do
  @moduledoc """
  What a prepared plan would do, in the terms policy is written in.

  Trusted code builds this from the verified caller and the provider's resolved
  plan, including everything its profiles expand to. Every field must be given, so
  a provider cannot leave one out by accident: use `nil` or an empty value for
  something the operation does not touch.

    * `scopes` are the caller's verified scopes and `required_scopes` those the
      operation declares.
    * `image` holds the full fingerprint and the remote name. An image already in
      the local store has the remote `"local"`.
    * `config` and `devices` carry the provider's `restricted` classification. Any
      value but `false` counts as restricted, and so does a device with a host path.
    * `limits` states every amount the operation consumes. `nil` is unbounded, which
      no grant covers.
  """

  @caller_fields [:principal, :scopes, :required_scopes, :target, :operation]
  @plan_fields [
    :plan_digest,
    :project,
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
          principal: String.t(),
          scopes: [String.t()],
          required_scopes: [String.t(), ...],
          target: String.t(),
          operation: String.t(),
          plan_digest: String.t(),
          project: String.t() | nil,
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

  @doc "The settings that need an approval on top of a grant."
  @spec restricted(t()) :: [{:config_key | :device_type, String.t()}]
  def restricted(%__MODULE__{config: config, devices: devices}) do
    keys = for item <- config, item.restricted != false, do: {:config_key, item.key}

    types =
      for item <- devices,
          item.restricted != false or item.host_path != nil,
          do: {:device_type, item.type}

    Enum.uniq(keys ++ types)
  end
end
