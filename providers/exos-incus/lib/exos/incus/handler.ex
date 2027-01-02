defmodule ExOS.Incus.Handler do
  @moduledoc """
  Creates instances exactly as ExOS admitted them, and reads them for agents.

  A submission sends one create and returns as soon as Incus has accepted it. The
  reference is then on disk, and the provider kit follows the operation with `lookup/3`.
  """
  @behaviour ExOS.Kit.Handler

  alias ExOS.Incus.{Backend, Host, Instances, Preview, Usage}
  alias ExOS.Kit.Context
  alias Opsmaru.Incus
  alias Opsmaru.Incus.Operations.{Composite, InstancePlan}

  # Refusals of `InstancePlan.submit/3` before it sends the create. Every other failure
  # counts as possibly accepted.
  @unsent ~w(connection image_remote_changed image_remote_unavailable invalid_input
             plan_mismatch restricted_input)

  # The longest that Incus is asked to wait in one lookup.
  @wait 60

  @impl true
  def prepare("incus_instance_create", input, context) do
    with {:ok, client} <- authorized(context, Map.get(input, "project", "default")),
         {:ok, prepared} <- InstancePlan.prepare(input, options(client, context)) do
      %{"plan" => plan, "digest" => digest, "effects" => effects} = prepared
      preview = Preview.create(plan, effects)
      {:ok, %{plan: plan, digest: digest, effects: effects, preview: preview}}
    else
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  @impl true
  def digest("incus_instance_create", plan), do: InstancePlan.digest(plan)

  @impl true
  def submit("incus_instance_create", plan, digest, context) do
    # The authority may have changed since the plan was made.
    case authorized(context, plan["project"]) do
      {:ok, client} ->
        options = [wait_seconds: 0] ++ options(client, context)
        plan |> InstancePlan.submit(digest, options) |> submitted(plan["project"])

      {:error, refusal} ->
        {:not_submitted, refusal}
    end
  end

  defp submitted({:ok, %{"operation_id" => id} = result}, project) do
    ref = id && %{"operation_id" => id, "project" => project}

    case result["status"] do
      status when status in ["completed", "failed"] -> {:completed, ref, result}
      "running" -> {:accepted, ref}
      # Incus named the operation, and only the rest of its answer could not be read.
      "uncertain" when ref != nil -> {:accepted, ref}
      "uncertain" -> {:indeterminate, nil}
    end
  end

  # Incus refuses with a 4xx status before it starts anything. With another status a
  # cluster member may have accepted the create, and only its answer was lost.
  defp submitted({:error, %{"kind" => "native", "http_status" => status} = error}, _)
       when status in 400..499,
       do: {:not_submitted, refusal(error)}

  defp submitted({:error, %{"kind" => kind} = error}, _) when kind in @unsent,
    do: {:not_submitted, refusal(error)}

  defp submitted({:error, _}, _), do: {:indeterminate, nil}

  @impl true
  def lookup("incus_instance_create", ref, context) do
    case Backend.connect(context) do
      {:ok, client} ->
        options = Keyword.put(options(client, context), :scopes, ["incus.read"])
        input = Map.put(ref, "wait_seconds", @wait)
        "incus_operation_wait" |> Composite.run(input, options) |> looked_up()

      {:error, _} ->
        :unavailable
    end
  end

  defp looked_up({:ok, %{"status" => status} = result}) when status in ["completed", "failed"],
    do: {:completed, result}

  defp looked_up({:ok, %{"status" => "running", "wait_error" => nil}}), do: :running

  # Incus forgets an operation five seconds after its end.
  defp looked_up({:error, %{"kind" => "native", "http_status" => 404}}), do: :unknown
  defp looked_up(_), do: :unavailable

  # Incus would take its `default` project. ExOS names the one that it decided on.
  @impl true
  def read(operation, %{"project" => project} = input, context) do
    with {:ok, client} <- authorized(context, project),
         do: Instances.read(operation, Incus.project(client, project), input)
  end

  def read(_, _, _),
    do: {:error, %{kind: "project_required", message: "a read names its project"}}

  @impl true
  def usage(_operation, context) do
    with {:ok, client} <- Backend.connect(context),
         :ok <- Backend.restricted(client),
         do: Usage.read(client)
  end

  defp authorized(context, project) do
    with {:ok, client} <- Backend.connect(context),
         :ok <- Backend.authorize(client, project),
         do: {:ok, client}
  end

  defp options(client, %Context{restricted: restricted}) do
    [host: Host, caller: %{client: client, restricted: restricted}, scopes: ["incus.write"]]
  end

  defp refusal(%{"kind" => kind, "message" => message}), do: %{kind: kind, message: message}
  defp refusal(%{kind: _, message: _} = refusal), do: refusal
end
