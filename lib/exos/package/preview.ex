defmodule ExOS.Package.Preview do
  @moduledoc "Preview the entire resulting profile before a removal, update or rollback."
  @behaviour ExOS.Capability

  alias ExOS.Package
  alias ExOS.Package.{Plan, Profile}

  @impl true
  def descriptor do
    Package.descriptor(
      "preview",
      "Preview remove by name, update by pin or rollback by generation. Use package.generations for IDs.",
      %{"change" => Package.string(8), "selection" => Package.string(64)},
      Map.merge(Package.List.results(), %{
        "target" => Package.string(128),
        "base_generation" => Package.string(64),
        "change" => Package.string(8),
        "selection" => Package.string(64),
        "pin" => Package.string(64),
        "approval_required" => %{"type" => "boolean"},
        "plan_sha256" => Package.string(64)
      })
    )
  end

  @impl true
  def execute(context, %{"change" => change, "selection" => selection} = input) do
    with {:ok, %{state: _} = current} <- Package.snapshot(context, input),
         {:ok, plan, _} <- build(context, current, change, selection) do
      {:ok, plan}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  end

  @doc false
  def apply_change(
        context,
        %{"profile" => profile, "plan_sha256" => digest},
        change,
        selection
      ) do
    Package.exclusive(context, profile, fn current ->
      with {:ok, %{"plan_sha256" => ^digest}, next} <- build(context, current, change, selection),
           {:ok, _} <- Profile.commit(current, next, context.correlation_id) do
        {:ok, Package.List.result(next)}
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :unavailable}
      end
    end)
  end

  defp build(context, current, change, selection) do
    with {:ok, next} <- Profile.change(current, change, selection),
         true <- next.generation != current.generation do
      plan =
        Map.merge(Package.List.result(next), %{
          "target" => context.target,
          "base_generation" => current.generation,
          "change" => change,
          "selection" => selection,
          "pin" => next.pin,
          "approval_required" => true
        })

      {:ok, Plan.with_digest(plan), next}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  end
end
