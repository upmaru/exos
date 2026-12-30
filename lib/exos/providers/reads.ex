defmodule ExOS.Providers.Reads do
  @moduledoc """
  Decides whether a caller may run a read-only operation of a provider.

  The caller's signed scopes and the deployment policy decide. No host grant is needed.
  Discovery (`list/2`) and execution (`prepare/5`, then `admit/2`) ask the same question,
  so a caller finds exactly the reads that it can run.

    * A read acts in one project if its contract has the property `project`. If the
      input names none, ExOS fills in the only project that the policy allows this caller
      for this operation. If there are several, the refusal names them.
    * A read has no approval. One that the policy allows only with an approval is refused.
    * An operation that needs a plan is never found here.

  This module neither records anything nor contacts a provider. `ExOS.Catalog` lists the
  reads, `ExOS.Executions` prepares one and `ExOS.Dispatcher` runs it. The caller of
  `admit/2` journals the decision with its evidence, which names neither input nor
  projects.
  """
  alias ExOS.{Policy, Providers}
  alias ExOS.Policy.{Request, Store}
  alias ExOS.Providers.{Binding, Contract}

  @max_projects 32
  @digest_domain "exos-read-result/1"

  @enforce_keys [:binding, :contract, :input, :request, :chosen?]
  # The input can name an instance, so it stays out of error reports.
  @derive {Inspect, only: [:chosen?]}
  defstruct @enforce_keys

  @typedoc """
  A read with its complete input. `chosen?` says that ExOS filled in the project, which
  `request` names.
  """
  @type t :: %__MODULE__{
          binding: Binding.t(),
          contract: Contract.t(),
          input: map(),
          request: Request.t(),
          chosen?: boolean()
        }

  @type caller :: %{
          gateway: String.t(),
          principal: String.t(),
          target: String.t(),
          scopes: [String.t()]
        }

  @typedoc """
  Why a read is refused. `:unknown` says that the target has no active read with this ID
  and version. `evidence` is for the journal. Only `project_required` has
  `projects`, at most #{@max_projects}, and `more` if there are others. They are for the
  caller and never for the journal.
  """
  @type refusal ::
          %{code: :unknown | :unavailable | :invalid_input, evidence: map()}
          | %{
              code: :project_required,
              evidence: map(),
              projects: [String.t(), ...],
              more: boolean()
            }

  @doc "The active reads of a target, whoever may run them."
  @spec active(GenServer.server(), String.t()) :: [Contract.t()]
  def active(server \\ Providers, target) do
    for binding <- bindings(server, target),
        {_, %{effects: :read_only} = contract} <- binding.contracts,
        do: contract
  end

  @doc "The reads that this caller can run on its target now, by operation ID."
  @spec list(GenServer.server(), caller()) :: [Contract.t()]
  def list(server \\ Providers, caller) do
    with [_ | _] = active <- active(server, caller.target),
         {:ok, policy} <- Store.current() do
      now = System.os_time(:millisecond)

      reads =
        for contract <- active,
            match?({:ok, _}, granted(policy, request(caller, contract), contract, now)),
            do: contract

      Enum.sort_by(reads, & &1.operation_id)
    else
      _ -> []
    end
  end

  @doc """
  Checks a read before anything is recorded: the active operation, the caller's authority,
  the project, and the input against the contract.

  A caller without authority gets the same answer for every operation and input.
  """
  @spec prepare(GenServer.server(), caller(), String.t(), String.t(), map()) ::
          {:ok, t()} | {:error, refusal()}
  def prepare(server \\ Providers, caller, operation_id, version, input) do
    now = System.os_time(:millisecond)

    with {:ok, binding, contract} <- resolve(server, caller.target, operation_id, version),
         request = request(caller, contract),
         {:ok, policy} <- policy(),
         {:ok, granted} <- granted(policy, request, contract, now),
         {:ok, project, chosen?} <- project(policy, input, granted),
         input = if(chosen?, do: Map.put(input, "project", project), else: input),
         # With the project, because a contract can require one, and need not accept the
         # policy's name for it.
         :ok <- check_input(contract, input) do
      read = %__MODULE__{
        binding: binding,
        contract: contract,
        input: input,
        request: %{request | namespace: project},
        chosen?: chosen?
      }

      with {:ok, _} <- allowed(policy, read.request, now), do: {:ok, read}
    end
  end

  @doc """
  The final decision under the policy in force. Call it inside the journal transaction
  that records the read, so that it sees every activation that committed before. Returns
  the evidence for that entry.
  """
  @spec admit(t(), integer()) :: {:ok, map()} | {:error, refusal()}
  def admit(%__MODULE__{request: request} = read, now) do
    with {:ok, policy} <- policy(),
         {:ok, granted} <- granted(policy, request, read.contract, now),
         :ok <- if(read.chosen?, do: same(policy, request.namespace, granted), else: :ok),
         do: allowed(policy, request, now)
  end

  @doc "Whether the read's provider is still active with the binding it was prepared for."
  @spec current?(GenServer.server(), t()) :: boolean()
  def current?(server \\ Providers, %__MODULE__{binding: binding, contract: contract}) do
    Providers.resolve(server, binding.target, contract.operation_id) == {:ok, binding, contract}
  catch
    :exit, _ -> false
  end

  @doc "Whether a contract acts in a project, which its input then names."
  @spec project?(Contract.t()) :: boolean()
  def project?(contract), do: is_map(contract.input_schema["properties"]["project"])

  @doc """
  What the journal keeps of a result: its size, and a digest that confirms a copy only for
  someone who knows the submission's nonce. Both cover the result as JSON with its keys in
  byte order and without whitespace. This is not `ExOS.CanonicalJSON`, because a provider's
  numbers can be fractions or larger than that allows.
  """
  @spec fingerprint(String.t(), term()) :: %{String.t() => String.t() | non_neg_integer()}
  def fingerprint(nonce, result) do
    bytes = result |> sorted() |> Jason.encode!()
    digest = :crypto.hash(:sha256, [@digest_domain, 0, nonce, 0, bytes])
    %{"length" => byte_size(bytes), "sha256" => Base.encode16(digest, case: :lower)}
  end

  defp sorted(%{} = map) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, value} -> {key, sorted(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(value), do: value

  # The policy can have changed since ExOS chose the project.
  defp same(policy, project, granted) do
    case only(policy, granted) do
      {:ok, ^project} -> :ok
      {:ok, _} -> refuse(:unavailable, policy, "project_changed")
      error -> error
    end
  end

  # The active operation

  defp bindings(server, target) do
    Providers.bindings(server, target)
  catch
    :exit, _ -> []
  end

  defp resolve(server, target, operation_id, version) do
    case Providers.resolve(server, target, operation_id) do
      {:ok, binding, %{effects: :read_only, contract_version: ^version} = contract} ->
        {:ok, binding, contract}

      _ ->
        unknown()
    end
  catch
    :exit, _ -> unknown()
  end

  # The policy

  defp policy do
    with {:error, reason} <- Store.current(),
         do: refuse(:unavailable, %{"policy_reason" => Atom.to_string(reason)})
  end

  # A read consumes nothing and changes nothing, so everything but the project is empty.
  defp request(caller, contract) do
    %Request{
      gateway: caller.gateway,
      principal: caller.principal,
      scopes: caller.scopes,
      required_scopes: contract.permissions,
      target: caller.target,
      operation: contract.operation_id,
      plan_digest: nil,
      namespace: nil,
      image: nil,
      instance_type: nil,
      profiles: [],
      networks: [],
      config: [],
      devices: [],
      limits: %{}
    }
  end

  # Where the caller may run this read: a list of projects, or `:anywhere` for a contract
  # without one.
  defp granted(policy, request, contract, now) do
    request = %{request | namespace: nil}

    if project?(contract) do
      with [] <- Policy.namespaces(policy, request, now),
           {:ok, _} <- allowed(policy, request, now) do
        # Something covers the read, but in no project that all documents name.
        refuse(:unavailable, policy, "not_granted")
      else
        [_ | _] = projects -> {:ok, projects}
        error -> error
      end
    else
      with {:ok, _} <- allowed(policy, request, now), do: {:ok, :anywhere}
    end
  end

  defp allowed(policy, request, now) do
    case Policy.evaluate(policy, request, nil, now) do
      {:allow, _} -> {:ok, Policy.evidence(policy)}
      {:approval_required, _} -> refuse(:unavailable, policy, "approval_required")
      {:deny, denial} -> refuse(:unavailable, Policy.evidence(policy, denial))
    end
  end

  # The project

  defp project(_, input, _) when not is_map(input), do: refuse(:invalid_input, %{})

  defp project(_, %{"project" => project}, _) when is_binary(project) and project != "",
    do: {:ok, project, false}

  defp project(_, %{"project" => _}, _), do: refuse(:invalid_input, %{})
  defp project(_, _, :anywhere), do: {:ok, nil, false}

  defp project(policy, _, granted),
    do: with({:ok, one} <- only(policy, granted), do: {:ok, one, true})

  defp only(_, [project]), do: {:ok, project}

  defp only(policy, projects) do
    {:error, refusal} = refuse(:project_required, policy, "project_required")
    {named, rest} = Enum.split(projects, @max_projects)
    {:error, Map.merge(refusal, %{projects: named, more: rest != []})}
  end

  defp check_input(contract, input) do
    with {:error, :invalid_input} <- Contract.check_input(contract, input),
         do: refuse(:invalid_input, %{})
  end

  defp unknown, do: refuse(:unknown, %{})

  defp refuse(code, policy, reason),
    do: refuse(code, Map.put(Policy.evidence(policy), "policy_reason", reason))

  defp refuse(code, evidence), do: {:error, %{code: code, evidence: evidence}}
end
