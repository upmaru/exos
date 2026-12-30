defmodule ExOS.Policy.Grant do
  @moduledoc """
  One entry of a policy document. It allows only what it lists, and it has to
  cover a whole request on its own: fields of different grants never combine.
  """

  alias ExOS.Policy.Request

  @lists [
    :principals,
    :targets,
    :operations,
    :namespaces,
    :images,
    :image_remotes,
    :profiles,
    :networks,
    :instance_types,
    :config_keys,
    :device_types,
    :host_paths
  ]

  defstruct [:id, :approval, limits: %{}, new_principals: []] ++ Enum.map(@lists, &{&1, []})

  @typedoc """
  What has to approve a request that the grant covers.

  | Value | A write | A read |
  | --- | --- | --- |
  | `:always` | A person | A person, so it is refused |
  | `:normal` | An approved normal or a person | A person, so it is refused |
  | `:restricted` | A person | Nobody, unless a setting is restricted |
  """
  @type approval :: :always | :normal | :restricted

  @type t :: %__MODULE__{
          id: String.t(),
          principals: [String.t()],
          new_principals: [%{gateway: String.t(), prefix: String.t()}],
          targets: [String.t()],
          operations: [String.t()],
          namespaces: [String.t()],
          images: [String.t()],
          image_remotes: [String.t()],
          profiles: [String.t()],
          networks: [String.t()],
          instance_types: [String.t()],
          config_keys: [String.t()],
          device_types: [String.t()],
          host_paths: [String.t()],
          limits: %{String.t() => pos_integer()},
          approval: approval()
        }

  @type violation :: {atom(), [String.t()]}

  @doc "The list fields, which are also the field names in a document."
  @spec lists() :: [atom()]
  def lists, do: @lists

  @doc """
  The value that counts for a request that all these grants cover, from every document.

  One counts only if each grant has it. `:normal` and `:restricted` each ask less than the
  other for one kind of operation, so together they are `:always`.
  """
  @spec approval([t(), ...]) :: approval()
  def approval([_ | _] = grants) do
    case Enum.uniq_by(grants, & &1.approval) do
      [%{approval: approval}] -> approval
      _ -> :always
    end
  end

  @doc "Whether the grant is about this caller, target and operation at all."
  @spec applies?(t(), Request.t()) :: boolean()
  def applies?(%__MODULE__{} = grant, %Request{} = request),
    do: names?(grant, Map.take(request, [:gateway, :principal, :target]), request.operation)

  @doc false
  def names?(%__MODULE__{} = grant, %{gateway: gateway} = caller, operation) do
    (caller.principal in grant.principals or new_principal?(grant, caller.principal, gateway)) and
      caller.target in grant.targets and operation in grant.operations
  end

  @doc """
  Whether the owner may name `principal` under this baseline grant although the grant does
  not list it. With a `gateway`, only an entry for that gateway counts. The prefix alone
  names nobody.
  """
  @spec new_principal?(t(), String.t(), String.t() | :any) :: boolean()
  def new_principal?(%__MODULE__{new_principals: entries}, principal, gateway \\ :any) do
    Enum.any?(entries, fn entry ->
      gateway in [:any, entry.gateway] and principal != entry.prefix and
        String.starts_with?(principal, entry.prefix)
    end)
  end

  @doc "What the request uses and the grant does not list. An empty list means it is covered."
  @spec violations(t(), Request.t()) :: [violation()]
  def violations(%__MODULE__{} = grant, %Request{} = request) do
    used = [
      namespaces: optional(request.namespace),
      images: image(request.image, :fingerprint),
      image_remotes: image(request.image, :remote),
      profiles: request.profiles,
      networks: request.networks,
      instance_types: optional(request.instance_type),
      config_keys: Enum.map(request.config, & &1.key),
      device_types: Enum.map(request.devices, & &1.type),
      host_paths: Enum.flat_map(request.devices, &optional(&1.host_path))
    ]

    unlisted =
      for {field, values} <- used,
          rest = Enum.uniq(values) -- Map.fetch!(grant, field),
          rest != [],
          do: {field, rest}

    case limit_violations(grant.limits, request.limits) do
      [] -> unlisted
      names -> unlisted ++ [limits: names]
    end
  end

  # A limit counts only when both sides name it. An amount the grant does not cap,
  # a cap the request does not state and an unbounded amount (nil) are all refused.
  defp limit_violations(caps, amounts) do
    (Map.keys(caps) ++ Map.keys(amounts))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reject(&within?(amounts[&1], caps[&1]))
  end

  defp within?(amount, cap) when is_integer(amount) and is_integer(cap), do: amount in 1..cap//1
  defp within?(_, _), do: false

  defp image(nil, _), do: []
  defp image(image, field), do: [Map.get(image, field)]

  defp optional(nil), do: []
  defp optional(value), do: [value]
end
