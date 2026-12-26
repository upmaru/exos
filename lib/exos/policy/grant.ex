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
    :projects,
    :images,
    :image_remotes,
    :profiles,
    :networks,
    :instance_types,
    :config_keys,
    :device_types,
    :host_paths
  ]

  defstruct [:id, :approval, limits: %{}] ++ Enum.map(@lists, &{&1, []})

  @type t :: %__MODULE__{
          id: String.t(),
          principals: [String.t()],
          targets: [String.t()],
          operations: [String.t()],
          projects: [String.t()],
          images: [String.t()],
          image_remotes: [String.t()],
          profiles: [String.t()],
          networks: [String.t()],
          instance_types: [String.t()],
          config_keys: [String.t()],
          device_types: [String.t()],
          host_paths: [String.t()],
          limits: %{String.t() => pos_integer()},
          approval: :always | :restricted
        }

  @type violation :: {atom(), [String.t()]}

  @doc "The list fields, which are also the field names in a document."
  @spec lists() :: [atom()]
  def lists, do: @lists

  @doc "Whether the grant is about this caller, target and operation at all."
  @spec applies?(t(), Request.t()) :: boolean()
  def applies?(%__MODULE__{} = grant, %Request{} = request),
    do: names?(grant, request.principal, request.target, request.operation)

  @doc false
  def names?(%__MODULE__{} = grant, principal, target, operation) do
    principal in grant.principals and target in grant.targets and operation in grant.operations
  end

  @doc "What the request uses and the grant does not list. An empty list means it is covered."
  @spec violations(t(), Request.t()) :: [violation()]
  def violations(%__MODULE__{} = grant, %Request{} = request) do
    used = [
      projects: optional(request.project),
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
