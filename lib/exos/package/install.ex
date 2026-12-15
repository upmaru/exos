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
        "name" => Package.string(64),
        "version" => Package.string(128)
      }
    )
  end

  @impl true
  def execute(context, %{"profile" => profile} = input) do
    Package.exclusive(context, profile, fn -> install(context, input) end)
  end

  defp install(context, %{"plan_sha256" => digest, "name" => name} = input) do
    with {:ok, %{state: _} = snapshot, selection, _} <- Package.resolve(context, input),
         %{"plan_sha256" => ^digest, "change" => "install"} <-
           Plan.build(context, snapshot, selection),
         {:ok, generation} <- Profile.install(snapshot, name) do
      {:ok, Map.put(selection, "generation", generation)}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  end
end
