defmodule ExOS.Package.Install do
  @moduledoc "Activate a reviewed install in the caller's assigned profile."
  @behaviour ExOS.Capability
  alias ExOS.Package
  alias ExOS.Package.{Plan, Profile}

  @impl true
  def descriptor do
    Package.mutation(
      "install",
      "Install a selection from package.plan using its exact digest and a single-use approval.",
      Package.selection(),
      %{
        "generation" => Package.string(128),
        "change" => Package.string(9),
        "name" => Package.string(64),
        "version" => Package.string(128)
      }
    )
  end

  @impl true
  def execute(context, %{"profile" => profile} = input) do
    Package.exclusive(context, profile, fn current ->
      with {:ok, _, selection, _} <- Package.resolve_in(current, input),
           {:ok, change, id} <- apply_plan(context, current, selection, input["plan_sha256"]) do
        {:ok, Map.merge(selection, %{"generation" => id, "change" => change})}
      end
    end)
  end

  defp apply_plan(context, current, selection, digest) do
    case Plan.build(context, current, selection) do
      %{"change" => "install", "plan_sha256" => ^digest} ->
        with {:ok, id} <- Profile.install(current, selection["name"], context.correlation_id),
             do: {:ok, "install", id}

      %{"change" => "unchanged", "plan_sha256" => ^digest} ->
        {:ok, "unchanged", current.generation}

      %{"change" => "unchanged"} ->
        # A retry can carry the original install digest. Prove that adding
        # just this package at this pin yields the observed generation.
        with {:ok, prior} <- Profile.prior_install(current, selection["name"]),
             %{"plan_sha256" => ^digest} <- Plan.build(context, prior, selection) do
          {:ok, "unchanged", current.generation}
        else
          _ -> {:error, :unavailable}
        end

      _ ->
        {:error, :unavailable}
    end
  end
end
