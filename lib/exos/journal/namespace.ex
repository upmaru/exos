defmodule ExOS.Journal.Namespace do
  @moduledoc """
  The namespace of a journal entry: one name for the part of its target that the entry is
  about, or nil if it is about none. ExOS core gives the name no meaning. It counts only
  together with the target, so an entry without a target cannot have one.

  An entry whose metadata says `namespace_unknown` has a namespace that ExOS does not know
  or did not write down. The name stands in the field alone and never in the metadata.

  `ExOS.Capability.Namespace` finds the namespace of a call.
  """

  # The names that the lists of a deployment policy can have, so every one of them fits.
  @name ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/

  @unknown %{"namespace_unknown" => true}

  # What is always about one namespace. An entry of these without it is a mistake in ExOS.
  @kinds ~w(normal)
  @policy_events ~w(namespace_opened namespace_closed namespace_access)

  # A governed write, by what only its entries have. The later ones cannot leave the
  # namespace out either, because `ExOS.Journal.Projection` compares it with the first one.
  @approval ~w(approval_requested approval_decided)

  @doc "Whether this can be the name of a namespace."
  @spec name?(term()) :: boolean()
  def name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc """
  Gives an entry its namespace: a name, `nil` for none, or `:unknown`. No entry gets one in
  another way.
  """
  @spec put(map(), String.t() | nil | :unknown) :: map()
  def put(attrs, :unknown) do
    attrs
    |> Map.put(:namespace, nil)
    |> Map.update(:metadata, @unknown, &Map.merge(&1, @unknown))
  end

  def put(attrs, namespace), do: Map.put(attrs, :namespace, namespace)

  @doc """
  Whether an entry with these attributes may be written. The metadata is the stored one, with
  strings as keys. The reason never has the name.
  """
  @spec check(map()) :: :ok | {:error, String.t()}
  def check(attrs) do
    metadata = attrs[:metadata] || %{}

    if is_map_key(metadata, "namespace"),
      do: {:error, "its metadata has a namespace"},
      else: check(attrs[:namespace], attrs, metadata)
  end

  defp check(nil, attrs, metadata),
    do: if(needed?(attrs.kind, metadata), do: {:error, "it has no namespace"}, else: :ok)

  defp check(name, attrs, metadata) do
    cond do
      not name?(name) -> {:error, "its namespace is not a valid name"}
      is_nil(attrs[:target]) -> {:error, "it has a namespace and no target"}
      metadata["namespace_unknown"] -> {:error, "it has a namespace and says it is unknown"}
      true -> :ok
    end
  end

  defp needed?("policy", %{"event" => event}), do: event in @policy_events
  defp needed?("execution_recorded", %{"governed" => "write"}), do: true
  defp needed?(kind, %{"policy_installation" => _}) when kind in @approval, do: true
  defp needed?("capability_intent", %{"approval_id" => _, "policy" => _}), do: true
  defp needed?(kind, _), do: kind in @kinds
end
