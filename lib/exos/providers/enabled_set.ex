defmodule ExOS.Providers.EnabledSet do
  @moduledoc """
  The providers that the operator enabled on this host: one JSON file for each, named
  after the provider.

  Only a new NixOS generation writes these files (`nix/modules/providers.nix`). A file
  that does not have exactly the expected form enables nothing.
  """
  alias ExOS.Capability.Policy

  @max_bytes 65_536
  @keys ~w(cassette generation label manifest provider socket target version)

  # The longest path that both Linux and macOS accept for a Unix socket.
  @max_socket 103

  @typedoc """
  `label` is the host label that the router serves from this provider, or nil. `manifest`
  and `cassette` are nil for a provider without operations.
  """
  @type entry :: %{
          provider: String.t(),
          label: String.t() | nil,
          version: String.t(),
          target: String.t(),
          generation: String.t(),
          socket: Path.t(),
          manifest: Path.t() | nil,
          cassette: Path.t() | nil
        }

  @doc "Every provider in the directory. A host without the directory has none."
  @spec load(Path.t()) ::
          {:ok, %{String.t() => {:ok, entry()} | {:error, :invalid_entry}}}
          | {:error, File.posix()}
  def load(directory) do
    case File.ls(directory) do
      {:ok, names} ->
        {:ok,
         for(
           name <- names,
           Path.extname(name) == ".json",
           id = Path.rootname(name),
           into: %{},
           do: {id, entry(directory, id)}
         )}

      {:error, :enoent} ->
        {:ok, %{}}

      error ->
        error
    end
  end

  @doc "Reads the entry of one provider."
  @spec entry(Path.t(), String.t()) :: {:ok, entry()} | {:error, :invalid_entry}
  def entry(directory, id) do
    with {:ok, json} <- read_object(Path.join(directory, id <> ".json"), @max_bytes),
         true <- Enum.sort(Map.keys(json)) == @keys,
         true <- json["provider"] == id and provider?(id),
         true <- version?(json["version"]) and Policy.identifier?(json["target"]),
         true <- generation?(json["generation"]) and label?(json["label"]),
         true <- path?(json["socket"]) and byte_size(json["socket"]) <= @max_socket,
         true <- files?(json["manifest"], json["cassette"]) do
      {:ok,
       %{
         provider: id,
         label: json["label"],
         version: json["version"],
         target: json["target"],
         generation: json["generation"],
         socket: json["socket"],
         manifest: json["manifest"],
         cassette: json["cassette"]
       }}
    else
      _ -> {:error, :invalid_entry}
    end
  end

  @doc "Reads a JSON object from a regular file of at most `max` bytes."
  @spec read_object(Path.t(), pos_integer()) :: {:ok, map()} | :error
  def read_object(path, max) do
    # A device or a pipe has no end, so the type counts as well as the size.
    with {:ok, %File.Stat{type: :regular}} <- File.stat(path),
         {:ok, {:ok, bytes}} when byte_size(bytes) <= max <-
           File.open(path, [:read, :binary, :raw], &:file.read(&1, max + 1)),
         {:ok, %{} = json} <- Jason.decode(bytes) do
      {:ok, json}
    else
      _ -> :error
    end
  end

  defp provider?(id), do: byte_size(id) <= 31 and Regex.match?(~r/\Aexos(-[a-z0-9]+)+\z/, id)

  defp version?(value),
    do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9._+-]{1,128}\z/, value)

  defp generation?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9]{1,20}\z/, value)

  # As in `nix/modules/providers.nix`, which also refuses a label that is used twice.
  defp label?(nil), do: true

  defp label?(value),
    do: is_binary(value) and Regex.match?(~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/, value)

  defp files?(nil, nil), do: true
  defp files?(manifest, cassette), do: path?(manifest) and path?(cassette)

  defp path?(path),
    do: is_binary(path) and Path.type(path) == :absolute and not String.contains?(path, <<0>>)
end
