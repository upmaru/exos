defmodule ExOS.Package do
  @moduledoc """
  Pinned discovery and profile-scoped selection. Only the operator supplies
  catalogs and filesystem bindings. Requests never evaluate Nix.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.Package.{Activation, Profile}

  @doc false
  def descriptor(id, description, parameters, results) do
    source = %{
      "profile" => string(128),
      "revision" => string(40),
      "nar_hash" => string(51),
      "system" => string(32)
    }

    %{
      operation_id: "package." <> id,
      contract_version: "1",
      description: description,
      input_schema: schema(Map.put(parameters, "profile", string(128))),
      result_schema: schema(Map.merge(source, results)),
      permissions: ["package." <> id],
      resource_fields: ["profile"],
      namespace_field: nil,
      effects: :read_only,
      idempotent: true,
      failure_codes: [:unavailable, :not_found],
      approval: :none,
      rollback: :not_applicable
    }
  end

  @doc false
  def mutation(id, description, parameters, results) do
    fields = Map.put(parameters, "plan_sha256", string(64))
    descriptor = descriptor(id, description, fields, results)

    %{
      descriptor
      | approval: :required,
        effects: :destructive,
        idempotent: false,
        rollback: :unsupported
    }
  end

  @doc false
  def exclusive(context, profile, fun) do
    locked({context.target, profile}, fn ->
      with {:ok, %{state: state} = current} <- snapshot(context, %{"profile" => profile}),
           :ok <- Activation.reconcile(state.root, current.generation) do
        fun.(current)
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  @doc false
  def locked({target, profile}, fun) do
    lock = {{__MODULE__, target, profile}, self()}

    case :global.trans(lock, fun, [node()], 0) do
      :aborted -> {:error, :unavailable}
      result -> result
    end
  end

  defp schema(fields) do
    %{
      "type" => "object",
      "properties" => fields,
      "required" => Enum.sort(Map.keys(fields)),
      "additionalProperties" => false
    }
  end

  @doc false
  def string(max), do: %{"type" => "string", "maxLength" => max}

  @doc false
  def selection, do: %{"name" => string(64), "revision" => string(40)}

  @doc false
  def snapshot(%{target: target}, %{"profile" => profile}) do
    key = {target, profile}

    case Application.get_env(:exos, __MODULE__, %{}) do
      %{^key => %{state: state}} -> Profile.current(state, key)
      %{^key => config} -> static(config, profile)
      _ -> {:error, :unavailable}
    end
  end

  defp static(snapshot, profile) do
    with {:ok, source, packages} <- catalog(snapshot),
         {:ok, current} <- current(snapshot, packages) do
      source = Map.put(source, "profile", profile)
      {:ok, Map.merge(current, %{source: source, packages: packages})}
    else
      _ -> {:error, :unavailable}
    end
  end

  @doc false
  def catalog(%{index: json, system: system, pin: %{"rev" => rev, "narHash" => hash}}) do
    with true <- system in ["aarch64-linux", "x86_64-linux"],
         true <- is_binary(json) and byte_size(json) <= 65_536,
         {:ok, %{"system" => ^system, "rev" => ^rev, "narHash" => ^hash, "packages" => packages}} <-
           CanonicalJSON.decode_canonical(json),
         true <- valid_source?(rev, hash) and valid_packages?(packages) do
      {:ok, %{"system" => system, "revision" => rev, "nar_hash" => hash}, packages}
    else
      _ -> :error
    end
  end

  def catalog(_), do: :error

  defp valid_source?(rev, "sha256-" <> digest) when is_binary(rev) do
    Regex.match?(~r/\A[0-9a-f]{40}\z/, rev) and
      match?({:ok, <<_::256>>}, Base.decode64(digest))
  end

  defp valid_source?(_, _), do: false

  defp valid_packages?(packages) when map_size(packages) in 1..32 do
    Enum.all?(packages, fn
      {name, %{"version" => version, "description" => description}}
      when byte_size(version) in 1..128 and byte_size(description) in 1..1024 ->
        Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_+-]{0,63}\z/, name)

      _ ->
        false
    end)
  end

  defp valid_packages?(_), do: false

  # An operator may expose a metadata-only snapshot without an activation binding.
  defp current(%{generation: generation, installed: installed}, packages)
       when byte_size(generation) in 1..128 and is_list(installed) and length(installed) <= 32 do
    if String.valid?(generation) and Enum.all?(installed, &Map.has_key?(packages, &1)) do
      {:ok, %{generation: generation, installed: installed}}
    end
  end

  defp current(_, _), do: :error

  @doc false
  def resolve(context, input) do
    with {:ok, snapshot} <- snapshot(context, input), do: resolve_in(snapshot, input)
  end

  @doc false
  def resolve_in(snapshot, %{"name" => name, "revision" => revision}) do
    with %{"revision" => ^revision} <- snapshot.source,
         {:ok, metadata} <- Map.fetch(snapshot.packages, name) do
      selection = Map.merge(snapshot.source, %{"name" => name, "version" => metadata["version"]})
      {:ok, snapshot, selection, metadata["description"]}
    else
      :error -> {:error, :not_found}
      _ -> {:error, :unavailable}
    end
  end
end
