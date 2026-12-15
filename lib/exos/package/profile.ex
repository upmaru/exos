defmodule ExOS.Package.Profile do
  @moduledoc """
  Operator-provisioned selections of immutable Nix outputs. Each profile has one
  writer (the local ExOS runtime) and a private directory outside workspaces.
  """

  alias ExOS.{CanonicalJSON, Package}

  @enforce_keys [:key, :root, :bundle]
  defstruct @enforce_keys

  @doc "Provision an empty selection or reopen the same profile on restart."
  def provision(parent, {target, profile} = key, bundle, system, pin) do
    root = Path.join(parent, digest([target, profile]))
    state = %__MODULE__{key: key, root: root, bundle: bundle}

    with true <- private?(parent) and directory?(bundle),
         {:ok, index} <- File.read(Path.join(bundle, "index.json")),
         config = %{state: state, system: system, pin: pin, index: index},
         {:ok, _, packages} <- Package.catalog(config),
         :ok <- initialize(state),
         {:ok, _} <- current(state, key, packages) do
      {:ok, config}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp initialize(state) do
    case File.mkdir(state.root) do
      :ok ->
        with :ok <- File.chmod(state.root, 0o700),
             {:ok, _} <- activate(state, []) do
          :ok
        end

      {:error, :eexist} ->
        if private?(state.root), do: :ok, else: :error

      _ ->
        :error
    end
  end

  @doc false
  def current(%__MODULE__{key: key, root: root} = state, key, packages) do
    with true <- private?(Path.dirname(root)) and private?(root) and directory?(state.bundle),
         {:ok, id} <- File.read_link(Path.join(root, "current")),
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, id),
         path = Path.join(root, id),
         true <- directory?(path),
         {:ok, entries} <- File.ls(path),
         names = Enum.sort(entries),
         true <- id == generation(state, names),
         true <- Enum.all?(names, &Map.has_key?(packages, &1)),
         true <- Enum.all?(names, &linked?(state, path, &1)) do
      {:ok, %{generation: id, installed: names, state: state}}
    else
      _ -> {:error, :unavailable}
    end
  end

  def current(_, _, _), do: {:error, :unavailable}

  defp linked?(state, path, name) do
    expected = output(state, name)
    File.read_link(Path.join(path, name)) == {:ok, expected} and File.dir?(expected)
  end

  @doc false
  def install(%{state: state, installed: installed, packages: packages}, name)
      when is_map_key(packages, name) do
    activate(state, Enum.sort([name | installed]))
  end

  # Publish only a complete link farm. Readers resolve current once, and the
  # old directory remains valid even if another generation becomes active.
  defp activate(%__MODULE__{root: root} = state, names) do
    id = generation(state, names)
    path = Path.join(root, id)
    token = Base.encode16(:crypto.strong_rand_bytes(16))
    staging = Path.join(root, "staging-" <> token)
    next = Path.join(root, "next-" <> token)

    with true <- Enum.all?(names, &File.dir?(output(state, &1))),
         :ok <- File.mkdir(staging),
         true <- Enum.all?(names, &link(state, staging, &1)),
         :ok <- File.rename(staging, path),
         :ok <- File.ln_s(id, next),
         :ok <- File.rename(next, Path.join(root, "current")) do
      {:ok, id}
    else
      _ ->
        File.rm(next)
        File.rm_rf(staging)
        {:error, :unavailable}
    end
  end

  defp link(state, path, name) do
    File.ln_s(output(state, name), Path.join(path, name)) == :ok
  end

  defp output(state, name), do: Path.join([state.bundle, "packages", name])
  defp generation(state, names), do: digest([state.bundle, names])

  defp digest(value),
    do: :crypto.hash(:sha256, CanonicalJSON.encode!(value)) |> Base.encode16(case: :lower)

  defp private?(path) do
    Path.type(path) == :absolute and
      match?(
        {:ok, %{type: :directory, mode: mode}} when Bitwise.band(mode, 0o077) == 0,
        File.lstat(path)
      )
  end

  defp directory?(path) do
    Path.type(path) == :absolute and match?({:ok, %{type: :directory}}, File.lstat(path))
  end
end
