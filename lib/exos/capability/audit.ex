defmodule ExOS.Capability.Audit do
  @moduledoc """
  Durable record of capability dispatch. Metadata holds operation identifiers,
  plan digests, decisions and stable outcome codes. Arguments and results are
  only ever stored as content sealed to the reader key: a local caller's input
  with its intent or denial, and the response with its outcome. A gateway's
  input is already sealed in the `request` entry of its submission. The result of a
  provider's read is not stored at all, only its size and a digest.
  """

  import Ecto.Query

  alias ExOS.{CanonicalJSON, Capability}
  alias ExOS.Capability.{Governance, Namespace, Policy}
  alias ExOS.Executions.Execution
  alias ExOS.Journal
  alias ExOS.Journal.{Content, Entry, Projection}
  alias ExOS.Providers.Reads
  alias ExOS.{Repo, UUIDv7}

  @kinds ~w(capability_denied capability_intent capability_accepted capability_outcome capability_reconciled approval_requested approval_decided approval_expired)

  @doc false
  # `refused` can have the `input`, its sealed form as `request`, the `evidence` of a policy
  # and the `execution_id`, if this refusal ends it.
  def reject(caller, operation_id, id, code, refused \\ %{})
      when code in [
             :unavailable,
             :invalid_input,
             :approval_required,
             :limit_exceeded,
             :reader_key_unavailable
           ] do
    identity =
      case Policy.identity(caller) do
        {:ok, fields} -> fields
        :error -> %{}
      end

    execution_id = refused[:execution_id]

    metadata =
      Map.merge(refused[:evidence] || %{}, %{
        # An execution already names its operation. Otherwise it is text from the caller.
        "operation_id" =>
          if(execution_id || Capability.operation_id?(operation_id), do: operation_id),
        "correlation_id" => id,
        "code" => Atom.to_string(code)
      })

    attrs =
      identity
      |> attrs("capability_denied", link(metadata, execution_id))
      |> Journal.Namespace.put(namespace(identity[:target], operation_id, id, refused[:input]))

    # Without a reader key the denial is still recorded, only without its input.
    recorded =
      with {:error, :reader_key_unavailable} <-
             Content.with_sealed(refused[:request], &commit(Map.put(attrs, :content, &1))),
           do: commit(attrs)

    with {:ok, _} <- recorded, do: {:error, code}
  end

  # A refusal of something recorded has its namespace, whatever the policy opens by now.
  defp namespace(target, operation_id, id, input) do
    case Namespace.recorded(target, id) do
      {:ok, namespace} -> namespace
      :error -> Namespace.refused(target, operation_id, input)
    end
  end

  @doc false
  def intent(context, %{effects: :read_only} = descriptor, input, content, request \\ nil) do
    attrs =
      context
      |> attrs("capability_intent", intent_metadata(context, descriptor))
      |> Journal.Namespace.put(Namespace.of(descriptor, input))
      |> Map.put(:content, content)

    if Governance.governed?(descriptor),
      do: Journal.Writer.run(fn -> admit(attrs, descriptor, request) end),
      else: commit(attrs)
  end

  # The policy check and the intent share one transaction.
  defp admit(attrs, descriptor, request) do
    now = System.os_time(:millisecond)

    with {:ok, evidence} <- Governance.admit(descriptor, request, nil, now),
         do: append_and_project(update_in(attrs.metadata, &Map.merge(&1, evidence)), now)
  end

  @doc false
  # The same for a recorded read of a provider. The policy decides here for the last time.
  def read_intent(context, %Reads{} = read) do
    metadata = intent_metadata(context, read.contract)

    Journal.Writer.run(fn ->
      now = System.os_time(:millisecond)

      case Reads.admit(read, now) do
        {:ok, evidence} ->
          context
          |> attrs("capability_intent", Map.merge(metadata, evidence))
          |> append_and_project(now)

        # A project that can no longer be chosen is a refusal like any other by now.
        {:error, %{evidence: evidence}} ->
          {:error, {:policy, :unavailable, evidence}}
      end
    end)
  end

  @doc false
  def link(metadata, nil), do: metadata
  def link(metadata, id), do: Map.put(metadata, "execution_id", id)

  @doc false
  def intent_metadata(context, descriptor) do
    %{
      "operation_id" => descriptor.operation_id,
      "contract_version" => descriptor.contract_version,
      "correlation_id" => context.correlation_id,
      "decision" => "allow"
    }
    |> Map.merge(Map.get(context, :provider, %{}))
    |> link(context[:execution_id])
  end

  # A result is released only once it is recorded. If the reader key is withdrawn
  # while the handler runs, the outcome is `withheld` and the entry says why.
  @doc false
  def finish(%Entry{kind: "capability_intent"} = intent, {:ok, result} = outcome, withheld) do
    attrs = outcome_attrs(intent, outcome)

    result
    |> CanonicalJSON.encode!()
    |> Content.with_sealed(&commit(Map.put(attrs, :content, &1)))
    |> case do
      {:ok, _} ->
        outcome

      {:error, :reader_key_unavailable} ->
        attrs = outcome_attrs(intent, {:error, withheld})
        attrs = put_in(attrs, [:metadata, "withheld"], "reader_key_unavailable")
        with {:ok, _} <- commit(attrs), do: {:error, withheld}

      error ->
        error
    end
  end

  def finish(%Entry{kind: "capability_intent"} = intent, outcome, _) do
    with {:ok, _} <- commit(outcome_attrs(intent, outcome)) do
      case outcome do
        {:void, _} -> {:error, :unavailable}
        :revoked -> {:error, :unavailable}
        other -> other
      end
    end
  end

  @doc false
  # The caller gets the result only after its size and digest are recorded.
  def finish_read(intent, {:ok, result} = outcome, nonce) do
    attrs = outcome_attrs(intent, outcome)
    attrs = put_in(attrs, [:metadata, "result"], Reads.fingerprint(nonce, result))
    with {:ok, _} <- commit(attrs), do: outcome
  end

  def finish_read(intent, outcome, _), do: finish(intent, outcome, :failed)

  @doc false
  # What became of a write after its intent, inside a write of the journal writer.
  def progress(%Entry{kind: "capability_intent"} = intent, kind, fields, content) do
    metadata = intent |> follow_up() |> Map.merge(fields)

    intent
    |> attrs(kind, metadata)
    |> Map.put(:content, content)
    |> append_and_project()
  end

  defp outcome_attrs(intent, outcome) do
    metadata =
      intent |> follow_up() |> Map.put("code", code(outcome)) |> Map.merge(unsent(outcome))

    attrs(intent, "capability_outcome", metadata)
  end

  # What every entry after an intent repeats of it.
  defp follow_up(intent) do
    intent
    |> Journal.metadata()
    |> Map.take([
      "operation_id",
      "contract_version",
      "correlation_id",
      "approval_id",
      "execution_id",
      "policy"
    ])
    |> Map.put("intent_sequence", intent.sequence)
  end

  # Startup only. No registered handler exists yet and a journal intent alone
  # cannot prove whether its effect happened. Never replay the operation. An execution
  # in `collecting` still gets its outcome from the output that is being collected, and a
  # write that a provider may have got from the provider's receipt.
  @doc false
  def reconcile(collecting \\ []) do
    if Process.whereis(ExOS.DispatchWorkers) do
      {:error, :dispatch_active}
    else
      reconcile_after(0, collecting)
    end
  end

  defp reconcile_after(cursor, collecting) do
    case Journal.Writer.run(fn -> recover_batch(cursor, collecting) end) do
      {:ok, :done} -> :ok
      {:ok, next} -> reconcile_after(next, collecting)
      {:error, _} -> {:error, :journal_unavailable}
    end
  end

  defp recover_batch(cursor, collecting) do
    # Unary + removes the column's INTEGER affinity so SQLite can use the
    # JSON expression index for one point lookup per intent.
    missing =
      from intent in Entry,
        left_join: outcome in Entry,
        on:
          outcome.kind == "capability_outcome" and
            fragment(
              "json_extract(?, '$.intent_sequence') = +?",
              outcome.metadata,
              intent.sequence
            ),
        where:
          intent.kind == "capability_intent" and intent.sequence > ^cursor and
            is_nil(outcome.sequence),
        where: fragment("json_extract(?, '$.provider') IS NULL", intent.metadata),
        where:
          coalesce(fragment("json_extract(?, '$.execution_id')", intent.metadata), "") not in ^collecting,
        order_by: intent.sequence,
        limit: 64

    missing
    |> Repo.all()
    |> Enum.reduce_while({:ok, :done}, &recover_intent/2)
  end

  defp recover_intent(intent, _) do
    attrs = outcome_attrs(intent, {:error, :indeterminate})
    recovered = put_in(attrs, [:metadata, "recovery"], "restart")

    case append_and_project(recovered) do
      {:ok, _} -> {:cont, {:ok, intent.sequence}}
      _ -> {:halt, {:error, :journal_unavailable}}
    end
  end

  # Only where it is certain that the provider was not called.
  defp unsent({:void, reason}), do: %{"submitted" => false, "reason" => reason}
  defp unsent(_), do: %{}

  defp code(:revoked), do: "revoked"
  defp code({:void, _}), do: "revoked"
  defp code({:ok, _}), do: "ok"

  defp code({:error, reason})
       when reason in [
              :not_found,
              :unavailable,
              :limit_exceeded,
              :failed,
              :incomplete,
              :transfer_limit,
              :indeterminate,
              :approval_required
            ],
       do: Atom.to_string(reason)

  defp commit(%{metadata: %{"execution_id" => _}} = attrs) do
    Journal.Writer.run(fn -> append_and_project(attrs) end)
  end

  defp commit(attrs), do: Journal.append(attrs)

  defp append_and_project(attrs), do: append_and_project(attrs, System.os_time(:millisecond))

  @doc false
  def append_and_project(%{metadata: %{"execution_id" => id}} = attrs, now) do
    record = Projection.checked(Execution, id)
    # Every entry of an execution belongs where its first one does.
    attrs = Journal.Namespace.put(attrs, record.namespace)
    attrs = put_in(attrs, [:metadata, "step_id"], record.step_id)
    append = fn -> append(attrs, now) end

    with {:ok, {_, entry}} <- Projection.move(record, attrs.kind, attrs.metadata, append),
         do: {:ok, entry}
  end

  def append_and_project(attrs, now), do: append(attrs, now)

  # A gateway's input is sealed already, so its intent carries no content for the
  # journal to check. Check here, under the write lock, or work could start after
  # the key was withdrawn while the intent was queued.
  defp append(attrs, now) do
    with {:ok, _} <- require_reader(attrs), do: Journal.append_in_transaction(attrs, now)
  end

  defp require_reader(%{kind: "capability_intent"}), do: Content.require_reader()
  defp require_reader(_), do: {:ok, nil}

  # What follows an intent belongs where the intent does. A caller names no namespace.
  defp attrs(%Entry{} = intent, kind, metadata) do
    intent
    |> Map.from_struct()
    |> attrs(kind, metadata)
    |> Journal.Namespace.put(intent.namespace)
  end

  defp attrs(identity, kind, metadata) do
    identity
    |> Map.take([:gateway, :principal, :target])
    |> Map.merge(%{kind: kind, metadata: metadata})
  end

  @doc """
  Returns the operator's target-local dispatch history in journal sequence order.
  A missing grant, invalid ID and missing record all return the same error.
  """
  def lookup(caller, correlation_id) when byte_size(correlation_id) == 36 do
    with true <- Policy.audit_reader?(caller) or Governance.operator_reader?(caller),
         {:ok, id} <- UUIDv7.cast(correlation_id) do
      history(caller.target, id)
    else
      _ -> {:error, :unavailable}
    end
  rescue
    ExOS.Policy.UnavailableError -> {:error, :journal_unavailable}
  end

  def lookup(_, _), do: {:error, :unavailable}

  defp history(target, id) do
    query =
      from e in Entry,
        where:
          e.target == ^target and e.kind in @kinds and
            fragment("json_extract(?, '$.correlation_id')", e.metadata) == ^id,
        order_by: e.sequence,
        # A governed write has under one ID its request, decision, intent and outcome, what
        # the provider's backend accepted, and the correction of its outcome.
        limit: 6

    case Repo.all(query) do
      [] -> {:error, :unavailable}
      entries -> {:ok, Enum.map(entries, &project/1)}
    end
  rescue
    _ -> {:error, :journal_unavailable}
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  defp project(entry) do
    metadata =
      entry
      |> Journal.metadata()
      |> Map.take(
        ~w(correlation_id operation_id contract_version decision intent_sequence outcome_sequence code approval_id plan_sha256 expires_at request_sequence decision_sequence recovery withheld execution_id policy policy_reason policy_layer result submitted reason provider native_operation_id)
      )

    entry
    |> Map.take([:sequence, :recorded_at, :kind, :target, :namespace, :principal, :gateway])
    |> Map.put(:metadata, metadata)
  end
end
