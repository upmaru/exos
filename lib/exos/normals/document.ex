defmodule ExOS.Normals.Document do
  @moduledoc """
  The document `exos-normal/1`: for whom an approved normal holds, and its limits.

      {"format": "exos-normal/1",
       "gateway": "macus", "principal": "agent:build", "target": "tgt_7c1f9e",
       "operation": "incus_instance_create", "namespace": "web", "revision": 3,
       "instance": {
         "images": [{"remote": "local", "fingerprint": "…"}],
         "instance_types": [], "profiles": [], "networks": [],
         "config_keys": [], "device_types": [],
         "limits": {"cpu": 2, "memory_bytes": 1073741824, "disk_bytes": 2147483648}},
       "namespace_total": {
         "instances": 4, "cpu": 8, "memory_bytes": 4294967296, "disk_bytes": 8589934592}}

  Every field is required and no other is allowed, so nothing that the owner did not see can
  be missing without notice. The names are those that a deployment policy can list. There is
  no field for a path of the host.

  A journal entry has `target` and `namespace` only in its own fields, and the rest in its
  metadata (`metadata/1`, `from_entry/1`). The digest always covers the whole document:

      "sha256:" <> hex SHA-256("exos-normal/1" <> <<0>> <> canonical JSON)
  """

  alias ExOS.CanonicalJSON
  alias ExOS.Journal.Entry
  alias ExOS.Policy

  @format "exos-normal/1"
  @max_items 64
  @max_bytes 16_384
  @max_integer 9_007_199_254_740_991

  @key ~w(gateway principal target namespace operation)
  @fields ["format", "revision", "instance", "namespace_total" | @key]
  @lists ~w(instance_types profiles networks config_keys device_types)a
  @amounts ~w(cpu memory_bytes disk_bytes)

  # What an entry says beside the document.
  @beside ~w(event normal_id execution_id)

  @type t :: %{String.t() => term()}

  @typedoc "For whom and where a normal holds: the five fields of a document that say it."
  @type key :: %{String.t() => String.t()}

  @typedoc "What `ExOS.Policy.Request.restricted/1` says about a request."
  @type restricted :: [{:config_key | :device_type, String.t()}]

  @doc """
  Checks a new document. ExOS core cannot tell from a name whether a setting is restricted,
  because only the provider classifies them. So `restricted` has what is known about it.
  """
  @spec check(term(), restricted()) :: {:ok, t()} | {:error, :invalid_normal}
  def check(document, restricted) do
    with true <- valid?(document),
         [] <- Enum.filter(restricted, &listed?(document["instance"], &1)) do
      {:ok, document}
    else
      _ -> {:error, :invalid_normal}
    end
  end

  defp listed?(instance, {:config_key, name}), do: name in instance["config_keys"]
  defp listed?(instance, {:device_type, name}), do: name in instance["device_types"]

  @doc "A new document, which `check/2` has to accept. `limits` has its other two fields."
  @spec new(key(), pos_integer(), map()) :: map()
  def new(key, revision, limits) do
    # Limits that say one of the other fields too are not valid, whatever they say.
    %{"format" => @format, "revision" => revision}
    |> Map.merge(key)
    |> Map.merge(limits, fn _, _, _ -> nil end)
  end

  @doc "What the metadata of the entry that sets a normal has of its document."
  @spec metadata(t()) :: map()
  def metadata(document), do: Map.drop(document, ~w(target namespace))

  @doc "The whole document of an entry that sets a normal."
  @spec from_entry(Entry.t()) :: {:ok, t()} | {:error, :invalid_normal}
  def from_entry(%Entry{} = entry) do
    metadata = Jason.decode!(entry.metadata)

    # The entry has them in fields of its own. A second place could say something else.
    if Enum.any?(~w(target namespace), &is_map_key(metadata, &1)),
      do: {:error, :invalid_normal},
      else: metadata |> Map.drop(@beside) |> Map.merge(place(entry)) |> check([])
  end

  @doc "The key of the normal that an entry is about, from the entry's own document."
  @spec key(map()) :: key()
  def key(%{"metadata" => metadata} = entry),
    do: Map.merge(Map.take(metadata, @key), Map.take(entry, ~w(target namespace)))

  defp place(entry), do: %{"target" => entry.target, "namespace" => entry.namespace}

  @doc "The digest of the whole document."
  @spec digest(t()) :: String.t()
  def digest(document) do
    hash = :crypto.hash(:sha256, [@format, 0, CanonicalJSON.encode!(document)])
    "sha256:" <> Base.encode16(hash, case: :lower)
  end

  defp valid?(%{"format" => @format, "instance" => instance, "namespace_total" => total} = all) do
    exactly?(all, @fields) and key?(all) and positive?(all["revision"]) and
      instance?(instance) and amounts?(total, ["instances" | @amounts]) and fits?(all)
  end

  defp valid?(_), do: false

  # A gateway is an identifier like a target.
  defp key?(all) do
    Enum.all?(
      [
        targets: "gateway",
        principals: "principal",
        targets: "target",
        namespaces: "namespace",
        operations: "operation"
      ],
      fn {list, field} -> name?(list, all[field]) end
    )
  end

  defp instance?(%{"images" => images, "limits" => limits} = instance) do
    exactly?(instance, ["images", "limits" | Enum.map(@lists, &Atom.to_string/1)]) and
      list?(images, &image?/1) and amounts?(limits, @amounts) and
      Enum.all?(@lists, fn list ->
        list?(instance[Atom.to_string(list)], &name?(list, &1))
      end)
  end

  defp instance?(_), do: false

  defp image?(%{"remote" => remote, "fingerprint" => fingerprint} = image),
    do: map_size(image) == 2 and name?(:image_remotes, remote) and name?(:images, fingerprint)

  defp image?(_), do: false

  defp list?(list, item?) do
    is_list(list) and length(list) <= @max_items and Enum.uniq(list) == list and
      Enum.all?(list, item?)
  end

  defp amounts?(%{} = amounts, names),
    do: exactly?(amounts, names) and Enum.all?(amounts, fn {_, n} -> positive?(n) end)

  defp amounts?(_, _), do: false

  defp name?(list, value), do: Policy.Document.value?(list, value)
  defp exactly?(map, names), do: Enum.sort(Map.keys(map)) == Enum.sort(names)
  defp positive?(n), do: is_integer(n) and n in 1..@max_integer

  defp fits?(document) do
    match?({:ok, json} when byte_size(json) <= @max_bytes, CanonicalJSON.encode(document))
  end
end
