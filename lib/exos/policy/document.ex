defmodule ExOS.Policy.Document do
  @moduledoc """
  The versioned allowlist document `exos-policy/1`. See `docs/deployment-policy.md`.

  Parsing is closed. An unknown field, a repeated key or value, a wildcard or a value
  out of bounds makes the whole document malformed, because a rule that ExOS drops
  silently is one its author still relies on. Parsing says nothing about trust: the
  issuer, target, generation and revision are checked at activation.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.Policy.Grant

  @format "exos-policy/1"
  @max_bytes 262_144
  @max_items 256
  @max_integer 9_007_199_254_740_991

  @kinds %{
    "baseline" => :baseline,
    "owner_grants" => :owner_grants,
    "central" => :central,
    "standalone" => :standalone
  }

  @identifier ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @principal ~r/\A[A-Za-z0-9._:@\/+-]{1,256}\z/
  @operation ~r/\A[a-z][a-z0-9_.-]{0,127}\z/
  @name ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/
  @fingerprint ~r/\A[0-9a-f]{64}\z/
  @config_key ~r/\A[A-Za-z0-9_][A-Za-z0-9._\/:-]{0,511}\z/
  @type_name ~r/\A[a-z][a-z0-9-]{0,63}\z/
  @prefix ~r/\A[A-Za-z0-9._:@\/+-]{1,255}:\z/
  @limit ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @host_path ~r/\A(?=.{2,4096}\z)(\/[^\/\x00-\x1f\x7f*]+)+\z/

  @patterns %{
    principals: @principal,
    targets: @identifier,
    operations: @operation,
    namespaces: @name,
    images: @fingerprint,
    image_remotes: @name,
    profiles: @name,
    networks: @name,
    instance_types: @type_name,
    config_keys: @config_key,
    device_types: @type_name,
    host_paths: @host_path
  }

  # The principal of ExOS itself.
  @core "system:exos"

  # Without one of these a grant could never apply to anything.
  @grant_required [:principals, :targets, :operations]

  @required ~w(format kind issuer target revision grants)
  @optional ~w(not_before expires_at approvers operator_readers)

  # Only these two documents have an owner, who can set a normal.
  @with_owner [:baseline, :owner_grants]

  @capacity [
    :memory_bytes,
    :disk_bytes,
    :keep_free_memory_bytes,
    :keep_free_disk_bytes
  ]

  defstruct [
    :kind,
    :issuer,
    :target,
    :generation,
    :revision,
    :not_before,
    :expires_at,
    :digest,
    owners: [],
    grants: [],
    capacity: [],
    approvers: [],
    operator_readers: []
  ]

  @type kind :: :baseline | :owner_grants | :central | :standalone
  @type approver :: %{
          principals: [String.t()],
          targets: [String.t()],
          operations: [String.t()],
          namespaces: [String.t()]
        }

  @typedoc "What the host can safely give to all instances of the agents on a target."
  @type capacity :: %{
          target: String.t(),
          memory_bytes: pos_integer(),
          disk_bytes: pos_integer(),
          keep_free_memory_bytes: pos_integer(),
          keep_free_disk_bytes: pos_integer()
        }
  @type t :: %__MODULE__{
          kind: kind(),
          issuer: String.t(),
          target: String.t(),
          generation: pos_integer() | nil,
          revision: pos_integer(),
          not_before: non_neg_integer() | nil,
          expires_at: pos_integer() | nil,
          digest: String.t(),
          owners: [String.t()],
          grants: [Grant.t()],
          capacity: [capacity()],
          approvers: [approver()],
          operator_readers: [%{principals: [String.t()], targets: [String.t()]}]
        }

  @doc "The size of the largest document that ExOS accepts."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "Whether a list of this name in a document can have `value`."
  @spec value?(atom(), term()) :: boolean()
  def value?(list, value), do: matches?(value, Map.fetch!(@patterns, list))

  @doc "Parses JSON. The digest covers the canonical encoding, so whitespace does not change it."
  @spec parse(binary()) :: {:ok, t()} | {:error, :policy_malformed | :policy_format_unsupported}
  def parse(json) when is_binary(json) and byte_size(json) <= @max_bytes do
    with {:ok, ordered} <- Jason.decode(json, objects: :ordered_objects),
         {:ok, fields} when is_map(fields) <- plain(ordered),
         :ok <- supported(fields),
         {:ok, canonical} <- CanonicalJSON.encode(fields),
         {:ok, document} <- document(fields) do
      digest = :crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower)
      {:ok, %{document | digest: "sha256:" <> digest}}
    else
      {:error, :policy_format_unsupported} = error -> error
      _ -> {:error, :policy_malformed}
    end
  end

  def parse(_), do: {:error, :policy_malformed}

  @doc "Whether `now` is inside the document's validity window."
  @spec valid_at?(t(), integer()) :: boolean()
  def valid_at?(%__MODULE__{not_before: not_before, expires_at: expires_at}, now) do
    (is_nil(not_before) or now >= not_before) and (is_nil(expires_at) or now < expires_at)
  end

  defp supported(%{"format" => @format}), do: :ok

  defp supported(%{"format" => format}) when is_binary(format),
    do: {:error, :policy_format_unsupported}

  defp supported(_), do: :error

  # Jason keeps the last of two equal keys. Refuse the document instead.
  defp plain(%Jason.OrderedObject{values: values}) do
    keys = Enum.map(values, &elem(&1, 0))

    with true <- keys == Enum.uniq(keys),
         {:ok, plain} <- collect(values, fn {_, value} -> plain(value) end) do
      {:ok, keys |> Enum.zip(plain) |> Map.new()}
    else
      _ -> :error
    end
  end

  defp plain(list) when is_list(list), do: collect(list, &plain/1)
  defp plain(value), do: {:ok, value}

  defp document(fields) do
    kind = @kinds[fields["kind"]]
    {required, optional} = shape(kind)

    with true <- closed?(fields, required, optional),
         true <- matches?(fields["issuer"], @principal),
         true <- matches?(fields["target"], @identifier),
         true <- positive?(fields["revision"]),
         true <- Enum.all?(["generation", "expires_at"], &optional_positive?(fields, &1)),
         true <- window?(Map.get(fields, "not_before", 0), fields["expires_at"]),
         {:ok, owners} <- owners(kind, fields),
         {:ok, grants} <- entries(fields["grants"], &grant(&1, kind)),
         true <- unique?(Enum.map(grants, & &1.id)),
         {:ok, capacity} <- entries(Map.get(fields, "capacity", []), &capacity/1),
         true <- unique?(Enum.map(capacity, & &1.target)),
         true <- kind != :baseline or bounded?(grants, capacity),
         {:ok, approvers} <- entries(Map.get(fields, "approvers", []), &approver/1),
         {:ok, readers} <- entries(Map.get(fields, "operator_readers", []), &reader/1),
         true <- only_new?(grants, owners, approvers ++ readers) do
      {:ok,
       %__MODULE__{
         kind: kind,
         issuer: fields["issuer"],
         target: fields["target"],
         generation: fields["generation"],
         revision: fields["revision"],
         not_before: fields["not_before"],
         expires_at: fields["expires_at"],
         owners: owners,
         grants: grants,
         capacity: capacity,
         approvers: approvers,
         operator_readers: readers
       }}
    else
      _ -> :error
    end
  end

  # Central policy is used while disconnected, so it always has an expiry.
  defp shape(:central), do: {@required ++ ~w(generation expires_at), @optional}
  defp shape(:baseline), do: {@required ++ ~w(owners), ["capacity" | @optional]}
  defp shape(kind) when not is_nil(kind), do: {@required, @optional}
  defp shape(nil), do: {[], []}

  defp owners(:baseline, fields), do: values(fields["owners"], @principal)
  defp owners(_, _), do: {:ok, []}

  defp grant(%{"id" => id, "approval" => approval} = fields, kind) do
    lists = Grant.lists()
    required = ["id", "approval" | Enum.map(@grant_required, &Atom.to_string/1)]
    optional = ["limits" | Enum.map(lists, &Atom.to_string/1)]
    optional = if kind == :baseline, do: ["new_principals" | optional], else: optional

    with true <- closed?(fields, required, optional),
         true <- matches?(id, @identifier),
         {:ok, approval} <- approval(approval, kind),
         {:ok, limits} <- limits(Map.get(fields, "limits", %{})),
         {:ok, new} <- entries(Map.get(fields, "new_principals", []), &new_principal/1),
         true <- unique?(new),
         {:ok, values} <- fields(fields, lists) do
      grant = %Grant{id: id, approval: approval, limits: limits, new_principals: new}
      {:ok, struct!(grant, values)}
    end
  end

  defp grant(_, _), do: :error

  defp new_principal(%{"gateway" => gateway, "prefix" => prefix} = entry)
       when map_size(entry) == 2 do
    if matches?(gateway, @identifier) and matches?(prefix, @prefix),
      do: {:ok, %{gateway: gateway, prefix: prefix}},
      else: :error
  end

  defp new_principal(_), do: :error

  # A prefix may not stand for a principal that has another part on this host.
  defp only_new?(grants, owners, entries) do
    taken = [@core | owners] ++ Enum.flat_map(entries, & &1.principals)
    prefixes = for grant <- grants, entry <- grant.new_principals, uniq: true, do: entry.prefix
    not Enum.any?(taken, &String.starts_with?(&1, prefixes))
  end

  defp approval("always", _), do: {:ok, :always}
  defp approval("restricted", _), do: {:ok, :restricted}
  defp approval("normal", kind) when kind in @with_owner, do: {:ok, :normal}
  defp approval(_, _), do: :error

  defp capacity(entry) when is_map(entry) do
    names = Enum.map(@capacity, &Atom.to_string/1)

    with true <- closed?(entry, ["target" | names], []),
         true <- matches?(entry["target"], @identifier),
         true <- Enum.all?(names, &positive?(entry[&1])) do
      amounts = Map.new(@capacity, &{&1, entry[Atom.to_string(&1)]})
      {:ok, Map.put(amounts, :target, entry["target"])}
    end
  end

  defp capacity(_), do: :error

  # Without a person the capacity is what protects the host, so each target needs one.
  defp bounded?(grants, capacity) do
    covered = MapSet.new(capacity, & &1.target)

    Enum.all?(
      grants,
      &(&1.approval != :normal or Enum.all?(&1.targets, fn t -> t in covered end))
    )
  end

  defp limits(limits) when is_map(limits) and map_size(limits) <= @max_items do
    if Enum.all?(limits, fn {name, cap} -> matches?(name, @limit) and positive?(cap) end),
      do: {:ok, limits},
      else: :error
  end

  defp limits(_), do: :error

  defp approver(entry), do: selector(entry, [:principals, :targets, :operations, :namespaces])
  defp reader(entry), do: selector(entry, [:principals, :targets])

  defp selector(entry, names) when is_map(entry) do
    with true <- closed?(entry, Enum.map(names, &Atom.to_string/1), []),
         {:ok, values} <- fields(entry, names),
         do: {:ok, Map.new(values)}
  end

  defp selector(_, _), do: :error

  defp fields(entry, names) do
    collect(names, fn name ->
      with {:ok, values} <-
             values(Map.get(entry, Atom.to_string(name), []), Map.fetch!(@patterns, name)),
           do: {:ok, {name, values}}
    end)
  end

  defp entries(list, parse) when is_list(list) and length(list) <= @max_items,
    do: collect(list, parse)

  defp entries(_, _), do: :error

  defp values(list, pattern) when is_list(list) and length(list) <= @max_items do
    if Enum.all?(list, &matches?(&1, pattern)) and unique?(list) and
         not Enum.any?(list, &dotted_path?/1),
       do: {:ok, list},
       else: :error
  end

  defp values(_, _), do: :error

  # A path with . or .. segments could name another directory than it seems to.
  defp dotted_path?("/" <> rest), do: Enum.any?(String.split(rest, "/"), &(&1 in [".", ".."]))
  defp dotted_path?(_), do: false

  defp collect(list, fun) do
    list
    |> Enum.reduce_while([], fn item, acc ->
      case fun.(item) do
        {:ok, value} -> {:cont, [value | acc]}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      values -> {:ok, Enum.reverse(values)}
    end
  end

  defp closed?(map, required, optional) do
    Enum.all?(required, &Map.has_key?(map, &1)) and
      Enum.all?(Map.keys(map), &(&1 in required or &1 in optional))
  end

  defp window?(from, nil), do: time?(from)
  defp window?(from, until), do: time?(from) and from < until

  defp optional_positive?(fields, name),
    do: not Map.has_key?(fields, name) or positive?(fields[name])

  defp positive?(value), do: is_integer(value) and value in 1..@max_integer
  defp time?(value), do: is_integer(value) and value in 0..@max_integer
  defp unique?(list), do: Enum.uniq(list) == list
  defp matches?(value, regex), do: is_binary(value) and Regex.match?(regex, value)
end
