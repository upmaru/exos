defmodule ExOS.Package.Adapter do
  @moduledoc """
  Package-backed capability namespaces. Only trusted host configuration can
  enable a particular bundle pin for a target, profile and package. No executable
  or version is selected by the caller.
  """

  alias ExOS.Git.Clone
  alias ExOS.Package

  # Qualify new versions alongside the corresponding pinned Nix bundle.
  @versions %{"git" => ["2.54.0"]}

  @doc false
  def valid?(descriptor) do
    case package(descriptor) do
      nil ->
        true

      _ ->
        "profile" in descriptor.resource_fields and
          descriptor.operation_id in descriptor.permissions
    end
  end

  @doc false
  def active?(descriptor, target, resources) do
    case package(descriptor) do
      nil ->
        true

      "git" when descriptor.operation_id == "git.clone" ->
        Clone.available?(target, resources) and enabled?(target, resources, "git")

      name ->
        enabled?(target, resources, name)
    end
  end

  defp enabled?(target, %{"profile" => profile}, name),
    do: match?({:ok, _}, resolve(target, profile, name))

  defp enabled?(_, _, _), do: false

  # Hold the same lock as activation through the final authorization check
  # and handler invocation. Never use a mutable current link for execution.
  @doc false
  def invoke(context, descriptor, input, fun) do
    case package(descriptor) do
      nil ->
        fun.(context)

      name ->
        invoke_package(context, input["profile"], name, fun)
    end
  end

  defp invoke_package(context, profile, name, fun) do
    Package.locked({context.target, profile}, fn ->
      case resolve(context.target, profile, name) do
        {:ok, binding} -> fun.(Map.put(context, :package, binding))
        :error -> :revoked
      end
    end)
  end

  defp package(%{operation_id: "git." <> _}), do: "git"
  defp package(_), do: nil

  defp resolve(target, profile, name) do
    key = {target, profile, name}

    with %{^key => pins} when length(pins) in 1..32 <- Application.get_env(:exos, __MODULE__, %{}),
         {:ok, %{state: state, pin: pin} = snapshot} <-
           Package.snapshot(%{target: target}, %{"profile" => profile}),
         true <- pin in pins and name in snapshot.installed,
         version = snapshot.packages[name]["version"],
         true <- version in @versions[name],
         {:error, :enoent} <- File.lstat(Path.join(state.root, "pending")),
         path = Path.join([state.bundle, "packages", name, "bin", name]),
         {:ok, %{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0 <-
           File.lstat(path) do
      {:ok,
       %{
         executable: path,
         root: state.root,
         version: version,
         generation: snapshot.generation,
         pin: pin
       }}
    else
      _ -> :error
    end
  end
end
