defmodule ExOS.Package do
  @moduledoc """
  Read-only package discovery against a trusted host snapshot. The host supplies
  the locked Nix index and current profile together. Requests never evaluate Nix.
  """

  alias ExOS.CanonicalJSON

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
      effects: :read_only,
      idempotent: true,
      failure_codes: [:unavailable, :not_found],
      approval: :none,
      rollback: :not_applicable
    }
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

    with %{^key => snapshot} <- Application.get_env(:exos, __MODULE__, %{}),
         %{index: json, system: system, generation: generation, installed: installed} <- snapshot,
         %{pin: %{"rev" => rev, "narHash" => hash}} <- snapshot,
         true <- system in ["aarch64-linux", "x86_64-linux"],
         true <- is_binary(json) and byte_size(json) <= 65_536,
         {:ok, %{"system" => ^system, "rev" => ^rev, "narHash" => ^hash, "packages" => packages}} <-
           CanonicalJSON.decode_canonical(json),
         true <- valid_source?(rev, hash) and valid_packages?(packages),
         true <- valid_generation?(generation, installed, packages) do
      source = %{"profile" => profile, "system" => system, "revision" => rev, "nar_hash" => hash}
      {:ok, %{source: source, packages: packages, generation: generation, installed: installed}}
    else
      _ -> {:error, :unavailable}
    end
  end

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

  # 8.1 previews an install within one pin. The host provides membership at that pin.
  defp valid_generation?(generation, installed, packages)
       when byte_size(generation) in 1..128 and is_list(installed) and length(installed) <= 32 do
    String.valid?(generation) and Enum.all?(installed, &Map.has_key?(packages, &1))
  end

  defp valid_generation?(_, _, _), do: false

  @doc false
  def resolve(context, %{"name" => name, "revision" => revision} = input) do
    with {:ok, snapshot} <- snapshot(context, input),
         %{"revision" => ^revision} <- snapshot.source,
         {:ok, metadata} <- Map.fetch(snapshot.packages, name) do
      selection = Map.merge(snapshot.source, %{"name" => name, "version" => metadata["version"]})
      {:ok, snapshot, selection, metadata["description"]}
    else
      :error -> {:error, :not_found}
      _ -> {:error, :unavailable}
    end
  end
end
