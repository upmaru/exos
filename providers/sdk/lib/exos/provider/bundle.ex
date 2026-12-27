defmodule ExOS.Provider.Bundle do
  @moduledoc """
  A provider's cassette and manifest, both built from its operation contracts.

  The contracts are one Tama operations profile document. Each operation also has
  `x-exos-contract-version`. A provider keeps the document in code and calls `build/3`
  when it is packaged. At start, `load!/3` checks that the packaged files still
  describe the running code, so that ExOS never advertises a contract that the
  provider does not enforce.
  """
  alias ExOS.Provider
  alias TamaDEX.{Cassette, Profile}

  @cassette "cassette.sqlite3"
  @manifest "manifest.json"
  @version "x-exos-contract-version"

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
      "protocols" => [Provider.protocol()],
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
    if Enum.all?(profile.operations, &Provider.identifier?(&1.extensions[@version])),
      do: {:ok, profile.operations},
      else: {:error, :missing_contract_version}
  end

  defp compile(operation) do
    {:ok, input} = JSONSchex.compile(operation.input_schema)
    {:ok, result} = JSONSchex.compile(operation.success_schema)

    {operation.operation_id,
     %{version: operation.extensions[@version], input: input, result: result}}
  end
end
