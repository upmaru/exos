defmodule ExOS.Package.Plan do
  @moduledoc "Preview a pinned install without changing a profile or issuing approval."
  @behaviour ExOS.Capability
  alias ExOS.{CanonicalJSON, Package}

  @impl true
  def descriptor do
    Package.descriptor(
      "plan",
      "Preview installation at a package.search revision. No activation or approval is performed.",
      Package.selection(),
      %{
        "target" => Package.string(128),
        "name" => Package.string(64),
        "version" => Package.string(128),
        "base_generation" => Package.string(128),
        "change" => Package.string(9),
        "approval_required" => %{"type" => "boolean"},
        "plan_sha256" => Package.string(64)
      }
    )
  end

  @impl true
  def execute(context, input) do
    with {:ok, snapshot, selection, _description} <- Package.resolve(context, input) do
      {:ok, build(context, snapshot, selection)}
    end
  end

  @doc false
  def build(context, snapshot, selection) do
    installed = selection["name"] in snapshot.installed

    plan =
      Map.merge(selection, %{
        "target" => context.target,
        "base_generation" => snapshot.generation,
        "change" => if(installed, do: "unchanged", else: "install"),
        "approval_required" => not installed
      })

    with_digest(plan)
  end

  @doc false
  def with_digest(plan) do
    digest = :crypto.hash(:sha256, CanonicalJSON.encode!(plan)) |> Base.encode16(case: :lower)
    Map.put(plan, "plan_sha256", digest)
  end
end
