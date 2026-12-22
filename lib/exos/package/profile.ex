defmodule ExOS.Package.Profile do
  @moduledoc """
  Operator-provisioned selections of immutable Nix outputs. Each profile has one
  writer (the local ExOS runtime) and a private directory outside workspaces.
  """

  alias ExOS.{CanonicalJSON, Package}
  alias ExOS.Package.Activation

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
         :ok <- Package.locked(key, fn -> reopen(state) end) do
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

  defp reopen(state) do
    with :ok <- initialize(state),
         {:ok, snapshot} <- current(state, state.key) do
      Activation.reconcile(state.root, snapshot.generation)
    end
  end

  defp initialize(state) do
    case File.mkdir(state.root) do
      :ok ->
        empty = generation(state, [])

        with :ok <- File.chmod(state.root, 0o700),
             :ok <- File.mkdir(Path.join(state.root, empty)) do
          File.ln_s(empty, Path.join(state.root, "current"))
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

  @doc false
  def retained(state, id) do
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

  def change(snapshot, "rollback", id) do
    if Activation.visible?(snapshot.state.root, id),
      do: retained(snapshot.state, id),
      else: {:error, :unavailable}
  end

  def change(_, _, _), do: {:error, :unavailable}

  @doc false
  def generations(state, cursor) do
    case File.ls(state.root) do
      {:ok, entries} ->
        ids =
          entries
          |> Enum.filter(&(&1 > cursor and valid_id?(&1)))
          |> Enum.sort()
          |> Stream.filter(&Activation.visible?(state.root, &1))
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
  def prior_install(snapshot, name) do
    names = List.delete(snapshot.installed, name)
    retained(snapshot.state, generation(snapshot.state, names))
  end

  @doc false
  def install(snapshot, name, correlation) do
    names = Enum.sort([name | snapshot.installed])
    catalog = snapshot.state.catalogs[snapshot.pin]

    with {:ok, next} <- selection(snapshot.state, snapshot.pin, catalog, names) do
      commit(snapshot, next, correlation)
    end
  end

  @doc false
  def commit(current, next, correlation) do
    root = next.state.root
    path = Path.join(root, next.generation)

    with {:ok, kind} <- destination(next, path) do
      prepare = &prepare(kind, next, path, &1)
      Activation.run(current.generation, next, kind, correlation, prepare)
    end
  end

  defp destination(next, path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        {:ok, :new}

      {:ok, %{type: :directory}} ->
        with {:ok, _} <- retained(next.state, next.generation), do: {:ok, :retained}

      _ ->
        {:error, :unavailable}
    end
  end

  defp prepare(:retained, _, _, _), do: :ok

  defp prepare(:new, next, path, staging) do
    with :ok <- File.mkdir(staging),
         true <- Enum.all?(next.installed, &link(next.state, staging, &1)) do
      File.rename(staging, path)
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
