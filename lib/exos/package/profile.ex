defmodule ExOS.Package.Profile do
  @moduledoc """
  Operator-provisioned selections of immutable Nix outputs. Each profile has one
  writer (the local ExOS runtime) and a private directory outside workspaces.
  """

  alias ExOS.{CanonicalJSON, Package}

  @enforce_keys [:key, :root, :bundle]
  defstruct @enforce_keys ++ [catalogs: %{}]

  @doc """
  Provision or reopen a profile. Additional {bundle, pin} pairs authorize
  specific update destinations and keep prior generations readable.
  """
  def provision(parent, {target, profile} = key, bundle, system, pin, alternatives \\ []) do
    root = Path.join(parent, digest([target, profile]))

    with true <- private?(parent) and is_list(alternatives) and length(alternatives) < 32,
         {:ok, catalogs} <- catalogs([{bundle, pin} | alternatives], system, profile),
         state = %__MODULE__{key: key, root: root, bundle: bundle, catalogs: catalogs},
         :ok <- initialize(state),
         {:ok, _} <- current(state, key) do
      {:ok, %{state: state, system: system, pin: pin}}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp catalogs(pairs, system, profile) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn pair, {:ok, acc} ->
      with {bundle, pin} <- pair,
           true <- is_binary(bundle) and directory?(bundle),
           {:ok, index} <- File.read(Path.join(bundle, "index.json")),
           {:ok, source, packages} <- Package.catalog(%{system: system, index: index, pin: pin}) do
        id = digest([bundle, index])

        catalog = %{
          bundle: bundle,
          source: Map.put(source, "profile", profile),
          packages: packages
        }

        {:cont, {:ok, Map.put(acc, id, catalog)}}
      else
        _ -> {:halt, :error}
      end
    end)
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
  def current(%__MODULE__{key: key, root: root} = state, key) do
    with true <- private?(Path.dirname(root)) and private?(root),
         {:ok, id} <- File.read_link(Path.join(root, "current")) do
      retained(state, id)
    else
      _ -> {:error, :unavailable}
    end
  end

  def current(_, _), do: {:error, :unavailable}

  defp retained(state, id) do
    with true <- valid_id?(id),
         path = Path.join(state.root, id),
         true <- directory?(path),
         {:ok, entries} <- File.ls(path),
         names = Enum.sort(entries),
         {pin, catalog} <- Enum.find(state.catalogs, fn {_, c} -> generation(c, names) == id end),
         {:ok, snapshot} <- selection(state, pin, catalog, names),
         true <- Enum.all?(names, &linked?(catalog, path, &1)) do
      {:ok, snapshot}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp valid_id?(id), do: Regex.match?(~r/\A[0-9a-f]{64}\z/, id)

  defp selection(state, pin, catalog, names) do
    if directory?(catalog.bundle) and
         Enum.all?(
           names,
           &(Map.has_key?(catalog.packages, &1) and File.dir?(output(catalog, &1)))
         ) do
      {:ok,
       %{
         state: %{state | bundle: catalog.bundle},
         pin: pin,
         installed: names,
         generation: generation(catalog, names),
         source: catalog.source,
         packages: catalog.packages
       }}
    else
      {:error, :unavailable}
    end
  end

  @doc false
  def change(snapshot, "remove", name) do
    if name in snapshot.installed do
      selection(
        snapshot.state,
        snapshot.pin,
        snapshot.state.catalogs[snapshot.pin],
        List.delete(snapshot.installed, name)
      )
    else
      {:error, :not_found}
    end
  end

  def change(snapshot, "update", pin) do
    case Map.fetch(snapshot.state.catalogs, pin) do
      {:ok, catalog} -> selection(snapshot.state, pin, catalog, snapshot.installed)
      :error -> {:error, :not_found}
    end
  end

  def change(snapshot, "rollback", id), do: retained(snapshot.state, id)
  def change(_, _, _), do: {:error, :unavailable}

  @doc false
  def generations(state, cursor) do
    case File.ls(state.root) do
      {:ok, entries} ->
        ids =
          entries
          |> Enum.filter(&(&1 > cursor and valid_id?(&1)))
          |> Enum.sort()
          |> Stream.filter(&match?({:ok, _}, retained(state, &1)))
          |> Enum.take(32)

        {:ok, ids}

      _ ->
        {:error, :unavailable}
    end
  end

  defp linked?(state, path, name) do
    expected = output(state, name)
    File.read_link(Path.join(path, name)) == {:ok, expected}
  end

  @doc false
  def install(%{state: state, installed: installed, packages: packages}, name)
      when is_map_key(packages, name) do
    activate(state, Enum.sort([name | installed]))
  end

  @doc false
  def commit("rollback", snapshot), do: publish(snapshot.state, snapshot.generation)
  def commit(_, snapshot), do: activate(snapshot.state, snapshot.installed)

  # Retained selections may recur, including the empty generation after removal.
  # Never overwrite a retained directory or follow an unexpected link.
  defp activate(state, names) do
    id = generation(state, names)
    path = Path.join(state.root, id)

    case File.lstat(path) do
      {:error, :enoent} ->
        with :ok <- build(state, path, names), do: publish(state, id)

      {:ok, %{type: :directory}} ->
        with {:ok, _} <- retained(state, id), do: publish(state, id)

      _ ->
        {:error, :unavailable}
    end
  end

  defp build(state, path, names) do
    staging = Path.join(state.root, "staging-" <> token())

    with true <- Enum.all?(names, &File.dir?(output(state, &1))),
         :ok <- File.mkdir(staging),
         true <- Enum.all?(names, &link(state, staging, &1)),
         :ok <- File.rename(staging, path) do
      :ok
    else
      _ ->
        File.rm_rf(staging)
        {:error, :unavailable}
    end
  end

  defp publish(state, id) do
    next = Path.join(state.root, "next-" <> token())

    with :ok <- File.ln_s(id, next),
         :ok <- File.rename(next, Path.join(state.root, "current")) do
      {:ok, id}
    else
      _ ->
        File.rm(next)
        {:error, :unavailable}
    end
  end

  defp token, do: Base.encode16(:crypto.strong_rand_bytes(16))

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
