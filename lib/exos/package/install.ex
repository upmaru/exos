defmodule ExOS.Package.Install do
  @moduledoc "Activate a reviewed install in the caller's assigned profile."
  @behaviour ExOS.Capability
  alias ExOS.Package
  alias ExOS.Package.{Plan, Profile}

  @impl true
  def descriptor do
    descriptor =
      Package.descriptor(
        "install",
        "Install a selection from package.plan using its exact digest and a single-use approval.",
        Map.put(Package.selection(), "plan_sha256", Package.string(64)),
        %{
          "generation" => Package.string(128),
          "name" => Package.string(64),
          "version" => Package.string(128)
        }
      )

    %{
      descriptor
      | approval: :required,
        effects: :destructive,
        idempotent: false,
        rollback: :unsupported
    }
  end

  @impl true
  def execute(context, %{"profile" => profile} = input) do
    lock = {{__MODULE__, context.target, profile}, self()}

    case :global.trans(lock, fn -> install(context, input) end, [node()], 0) do
      :aborted -> {:error, :unavailable}
      result -> result
    end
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
