defmodule ExOS.Providers.Writes do
  @moduledoc """
  The operations of providers that change something, as governed writes of ExOS.

  An active operation that needs a plan is found with `resolve/2`. Its descriptor has the
  fields of a core capability (`ExOS.Capability`), so the intake, the approval, the
  admission and the catalog treat it like one. That is no permission: the host's entry, the
  caller's scopes, the policy and an approval are still needed.

  Every operation without the mark of a read is a write here, whatever its contract says
  about being destructive. It acts in one namespace, in the field of its input that the
  contract declares.

  `plan/3` asks the provider for a plan, and `submit/2` sends exactly that plan, once. The
  provider's answer is a receipt. `ExOS.Executions.Submitted` records what it says.
  """
  alias ExOS.Capability
  alias ExOS.Policy.Request
  alias ExOS.Providers
  alias ExOS.Providers.{Binding, Client, Contract}

  # How long a provider may take until its backend has accepted the work. A shorter time
  # would leave more writes whose end nobody can know.
  @submit_ms 60_000
  @max_input 65_536
  @max_restricted 256

  @enforce_keys [:binding, :contract]
  defstruct @enforce_keys

  @type t :: %__MODULE__{binding: Binding.t(), contract: Contract.t()}

  @typedoc "What the provider resolved an input to. Only memory ever holds it."
  @type plan :: %{
          write: t(),
          plan: map(),
          digest: String.t(),
          guard: String.t(),
          restricted: [%{String.t() => String.t()}]
        }

  @typedoc "The step that a plan is submitted for, after its admission was recorded."
  @type step :: %{
          execution_id: String.t(),
          step_id: String.t(),
          policy: String.t(),
          submit_by: integer()
        }

  @doc "The active write with this ID on a target."
  @spec resolve(String.t() | nil, String.t()) ::
          {:ok, {Capability.descriptor(), t()}} | :error
  def resolve(target, operation_id) when is_binary(target) do
    with {:ok, binding, contract} <- Providers.resolve(target, operation_id),
         true <- write?(contract) do
      {:ok, {descriptor(contract), %__MODULE__{binding: binding, contract: contract}}}
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  def resolve(_, _), do: :error

  @doc "The active writes of a target, whoever may ask for them."
  @spec active(String.t()) :: [{Capability.descriptor(), t()}]
  def active(target) do
    for binding <- Providers.bindings(target),
        {_, contract} <- binding.contracts,
        write?(contract),
        do: {descriptor(contract), %__MODULE__{binding: binding, contract: contract}}
  catch
    :exit, _ -> []
  end

  defp write?(contract), do: contract.effects == :planned

  defp descriptor(contract) do
    contract
    |> Map.take(
      ~w(operation_id contract_version description permissions input_schema result_schema
         namespace_field)a
    )
    |> Map.merge(%{
      governed: true,
      max_input_bytes: @max_input,
      resource_fields: [contract.namespace_field],
      effects: :destructive,
      idempotent: false,
      failure_codes: [:failed],
      approval: :required,
      rollback: :unsupported
    })
  end

  @doc """
  What an approval binds of the provider. The guard is not a part of it: after a restart of
  the provider a decision is still recorded, and the provider then refuses the old plan.
  """
  @spec identity(t()) :: map()
  def identity(%__MODULE__{binding: binding}),
    do: Map.take(binding, [:provider, :version, :target, :generation, :cassette])

  @doc "Whether the operation is still active as it was."
  @spec current?(t()) :: boolean()
  def current?(%__MODULE__{binding: binding, contract: contract} = write) do
    case resolve(binding.target, contract.operation_id) do
      {:ok, {_, current}} ->
        identity(current) == identity(write) and
          current.contract.contract_version == contract.contract_version

      :error ->
        false
    end
  end

  @doc "How the intent of a write names its provider, to find the receipt later."
  @spec evidence(t(), integer()) :: %{String.t() => map()}
  def evidence(%__MODULE__{binding: binding}, submit_by) do
    %{
      "provider" => %{
        "id" => binding.provider,
        "generation" => binding.generation,
        "submit_by" => submit_by
      }
    }
  end

  @doc "The time after which a write that is admitted now is not submitted any more."
  @spec submit_by() :: integer()
  def submit_by do
    time = Application.get_env(:exos, __MODULE__, [])[:submit_ms] || @submit_ms
    System.os_time(:millisecond) + time
  end

  @doc """
  Asks the provider for a plan. Returns the part that the policy decides on, the preview for
  the approver, and what is submitted later. `:refused` is the provider's own answer, and
  `:unavailable` says nothing about the plan.
  """
  @spec plan(t(), map(), pos_integer()) ::
          {:ok, map(), map() | nil, plan()} | :refused | :unavailable
  def plan(%__MODULE__{binding: binding, contract: contract} = write, input, timeout) do
    case Client.plan(binding, contract, input, timeout) do
      {:ok, answer} ->
        planned(write, answer)

      {:error, {:refused, %{"kind" => kind}}} when kind in ["plan_refused", "invalid_input"] ->
        :refused

      _ ->
        :unavailable
    end
  end

  defp planned(write, %{"plan" => %{} = plan, "digest" => digest, "guard" => guard} = answer)
       when is_binary(digest) and is_binary(guard) do
    field = write.contract.namespace_field

    with %{^field => namespace} = effects <- answer["effects"],
         {:ok, request, restricted} <- effects(effects, namespace, digest) do
      held = %{write: write, plan: plan, digest: digest, guard: guard, restricted: restricted}
      {:ok, request, answer["preview"], held}
    else
      _ -> :unavailable
    end
  end

  defp planned(_, _), do: :unavailable

  # The effects in the terms of the policy. The provider names the namespace as in the input.
  # A field that is missing or has another form makes the plan unusable, because the policy
  # could not judge it.
  defp effects(
         %{
           "image" => image,
           "instance_type" => type,
           "profiles" => profiles,
           "networks" => networks,
           "config" => config,
           "devices" => devices,
           "limits" => limits
         },
         namespace,
         digest
       )
       when is_list(config) and is_list(devices) do
    request = %{
      plan_digest: digest,
      namespace: namespace,
      image: image(image),
      instance_type: type,
      profiles: profiles,
      networks: networks,
      config: for(%{"key" => key, "restricted" => r} <- config, do: %{key: key, restricted: r}),
      devices:
        for %{"type" => type, "host_path" => path, "restricted" => r} <- devices do
          %{type: type, host_path: path, restricted: r}
        end,
      limits: limits
    }

    restricted = restricted("config", config, "key") ++ restricted("device", devices, "name")

    if length(request.config) == length(config) and length(request.devices) == length(devices) and
         Request.plan?(request) and length(restricted) <= @max_restricted and
         Enum.all?(restricted, &is_binary(&1["name"])),
       do: {:ok, request, restricted},
       else: :unavailable
  end

  defp effects(_, _, _), do: :unavailable

  defp image(%{"remote" => remote, "fingerprint" => id}), do: %{remote: remote, fingerprint: id}
  defp image(nil), do: nil
  defp image(_), do: :invalid

  # What the approver saw as restricted is what ExOS admits.
  defp restricted(kind, settings, name) do
    for %{"restricted" => r} = setting <- settings,
        r != false,
        do: %{"kind" => kind, "name" => setting[name]}
  end

  @doc """
  Submits the plan as it was approved. **Call it once for each admitted step, and never
  again whatever it returns.** `{:void, reason}` is certain: the provider submitted nothing
  and will not. `:unknown` says that only the receipt can tell.
  """
  @spec submit(plan(), step()) :: {:receipt, map()} | {:void, String.t()} | :unknown
  def submit(%{write: write} = held, step) do
    body = %{
      "execution_id" => step.execution_id,
      "step_id" => step.step_id,
      "guard" => held.guard,
      "plan" => held.plan,
      "policy" => step.policy,
      "restricted" => held.restricted
    }

    case Client.submit(write.binding, write.contract, body, held.digest, step.submit_by) do
      {:ok, receipt} ->
        if receipt["plan_digest"] == held.digest, do: {:receipt, receipt}, else: :unknown

      {:error, failure} ->
        not_accepted(failure)
    end
  end

  # With these errors of the protocol the provider says that it submitted nothing.
  @unavailable ~w(busy deadline_exceeded guard_unavailable provider_failed)
  @refused ~w(unsupported_protocol invalid_request_id missing_deadline invalid_deadline
              missing_plan_digest invalid_request peer_refused not_found unknown_operation
              unsupported_contract plan_required read_only_operation binding_mismatch
              guard_mismatch plan_not_admitted body_too_large invalid_input plan_refused)

  # Any other answer, or none, is no proof. `outcome_unknown` and `receipt_conflict` even say
  # that there was a submission for this step.
  defp not_accepted(:not_sent), do: {:void, "provider_unavailable"}

  defp not_accepted({:refused, %{"kind" => kind}}) when kind in @unavailable,
    do: {:void, "provider_unavailable"}

  defp not_accepted({:refused, %{"kind" => kind}}) when kind in @refused,
    do: {:void, "provider_refused"}

  defp not_accepted(_), do: :unknown

  @doc """
  Reads the receipt of a step from the provider that got it, whatever generation runs now.
  This never submits anything.
  """
  @spec receipt(%{provider: String.t(), target: String.t(), id: String.t()}, pos_integer()) ::
          {:receipt, map()} | :not_found | :unknown
  def receipt(%{provider: provider, target: target, id: id}, timeout) do
    with %Binding{} = binding <-
           Enum.find(Providers.bindings(target), &(&1.provider == provider)),
         {:ok, receipt} <- Client.receipt(binding, id, timeout) do
      {:receipt, receipt}
    else
      {:error, {:refused, %{"kind" => "not_found"}}} -> :not_found
      _ -> :unknown
    end
  catch
    :exit, _ -> :unknown
  end

  @doc "The ID under which a provider keeps the receipt of a step."
  @spec receipt_id(String.t(), String.t()) :: String.t()
  def receipt_id(execution_id, step_id) do
    digest = :crypto.hash(:sha256, Jason.encode!([execution_id, step_id]))
    "sha256:" <> Base.encode16(digest, case: :lower)
  end
end
