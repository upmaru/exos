defmodule ExOS.ProviderKit.Bundle do
  @moduledoc """
  A provider's cassette and manifest, both built from its operation contracts.

  The contracts are one Tama operations profile document. Each operation also has
  `x-exos-contract-version`. A provider keeps the document in code and calls `build/3`
  when it is packaged. At start, `load!/3` checks that the packaged files still
  describe the running code, so that ExOS never advertises a contract that the
  provider does not enforce.

  An operation that changes nothing on the backend is marked with
  `x-exos-effects: "read_only"`. It must declare its largest result in bytes as
  `x-tama-bounds.max_output_bytes`, at most 256 KiB, and cannot be destructive. Every
  other operation needs a plan.

  Each operation says with `x-exos-namespace` which field of its input is the namespace,
  the part of the target that the policy decides on: the name of a string property at the
  top level, or `null` for none. Only a read can have none. An operation with the property
  `project` must declare that one. The field of a write cannot be called `image`,
  `instance_type`, `profiles`, `networks`, `config`, `devices` or `limits`, because the
  `effects` of its plan already use these names.
  """
  alias ExOS.ProviderKit
  alias TamaDEX.{Cassette, Profile}

  @cassette "cassette.sqlite3"
  @manifest "manifest.json"
  @version "x-exos-contract-version"
  @effects "x-exos-effects"
  @namespace "x-exos-namespace"
  @max_read 262_144

  # The `effects` of a plan have the namespace under its own field, beside these.
  @effect_fields ~w(image instance_type profiles networks config devices limits)

  @enforce_keys [:manifest, :operations]
  defstruct [:manifest, :operations]

  @type t :: %__MODULE__{manifest: map(), operations: %{String.t() => map()}}

  @doc """
  Writes the cassette and `manifest.json` to an existing directory.

  `:cassette` is the name by which callers address the operations. It is the provider's
  name with `_` for `-` by default.
  """
  @spec build(map(), Path.t(), provider: String.t(), version: String.t(), cassette: String.t()) ::
          {:ok, map()} | {:error, term()}
  def build(document, directory, opts) do
    provider = Keyword.fetch!(opts, :provider)
    version = Keyword.fetch!(opts, :version)
    name = Keyword.get(opts, :cassette, String.replace(provider, "-", "_"))
    cassette = [name: name, version: version]

    with {:ok, profile} <- Profile.validate(document),
         {:ok, operations} <- operations(profile),
         {:ok, built} <- Cassette.build([document], Path.join(directory, @cassette), cassette) do
      manifest =
        provider
        |> describe(version, operations)
        |> Map.put("cassette", %{
          "file" => @cassette,
          "name" => built.cassette,
          "digest" => built.digest,
          "sha256" => built.sha256
        })

      File.write!(Path.join(directory, @manifest), Jason.encode!(manifest, pretty: true))
      {:ok, manifest}
    end
  end

  @doc "Reads a built bundle and checks it against the contracts in the running code."
  @spec load!(map(), Path.t(), provider: String.t(), version: String.t()) :: t()
  def load!(document, directory, opts) do
    {:ok, profile} = Profile.validate(document)
    {:ok, operations} = operations(profile)
    manifest = directory |> Path.join(@manifest) |> File.read!() |> Jason.decode!()
    {cassette, described} = Map.pop(manifest, "cassette")

    with true <- described == describe(opts[:provider], opts[:version], operations),
         {:ok, verified} <-
           Cassette.verify(Path.join(directory, @cassette), sha256: cassette["sha256"]),
         true <- verified.content_digest == cassette["digest"],
         [%{digest: digest}] when digest == profile.digest <- verified.sources do
      %__MODULE__{manifest: manifest, operations: Map.new(operations, &compile/1)}
    else
      _ -> raise ArgumentError, "the provider bundle does not match the provider's contracts"
    end
  end

  @doc "The bundle of a provider that serves only a routed protocol."
  @spec routed(provider: String.t(), version: String.t()) :: t()
  def routed(opts) do
    manifest = opts[:provider] |> describe(opts[:version], []) |> Map.put("cassette", nil)
    %__MODULE__{manifest: manifest, operations: %{}}
  end

  @doc "Checks an input or a result against an operation's contract."
  @spec valid?(map(), :input | :result, term()) :: boolean()
  def valid?(operation, side, value),
    do: JSONSchex.validate(Map.fetch!(operation, side), value) == :ok

  defp describe(provider, version, operations) do
    %{
      "provider" => provider,
      "version" => version,
      "protocols" => [ProviderKit.protocol()],
      "operations" =>
        for operation <- operations do
          %{
            "operation_id" => operation.operation_id,
            "contract_version" => operation.extensions[@version]
          }
        end
    }
  end

  defp operations(profile) do
    cond do
      not Enum.all?(profile.operations, &ProviderKit.identifier?(&1.extensions[@version])) ->
        {:error, :missing_contract_version}

      not Enum.all?(profile.operations, &effects?/1) ->
        {:error, :invalid_effects}

      not Enum.all?(profile.operations, &namespace?/1) ->
        {:error, :invalid_namespace}

      true ->
        {:ok, profile.operations}
    end
  end

  # A misspelt mark is an error, not an operation that needs a plan. So is a read that
  # calls itself destructive.
  defp effects?(%{extensions: %{@effects => effects}} = operation) do
    effects == "read_only" and not operation.destructive and
      operation.bounds["max_output_bytes"] in 1..@max_read
  end

  defp effects?(_), do: true

  # A missing declaration is an error too, not an operation without a namespace. Without one
  # the policy would allow a read everywhere.
  defp namespace?(%{extensions: %{@namespace => field} = extensions} = operation) do
    case operation.input_schema["properties"] do
      %{"project" => _} when field != "project" -> false
      _ when is_nil(field) -> read?(extensions)
      %{^field => %{"type" => "string"}} -> read?(extensions) or field not in @effect_fields
      _ -> false
    end
  end

  defp namespace?(_), do: false

  defp read?(extensions), do: is_map_key(extensions, @effects)

  # The largest result of a read, or nil for an operation that needs a plan.
  defp max_read(%{extensions: %{@effects => "read_only"}, bounds: bounds}),
    do: bounds["max_output_bytes"]

  defp max_read(_), do: nil

  defp compile(operation) do
    {:ok, input} = JSONSchex.compile(operation.input_schema)
    {:ok, result} = JSONSchex.compile(operation.success_schema)

    {operation.operation_id,
     %{
       version: operation.extensions[@version],
       input: input,
       result: result,
       max_read: max_read(operation)
     }}
  end
end
