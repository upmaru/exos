defmodule ExOS.Capability.Audit do
  @moduledoc """
  Durable metadata for capability dispatch. Entries include operation
  identifiers, plan digests, decisions and stable outcome codes. Arguments,
  results and diagnostics stay out of journal metadata.
  """

  import Ecto.Query

  alias ExOS.Capability
  alias ExOS.Capability.Policy
  alias ExOS.Executions.Execution
  alias ExOS.Journal
  alias ExOS.Journal.{Entry, Projection}
  alias ExOS.{Repo, UUIDv7}

  @kinds ~w(capability_denied capability_intent capability_outcome approval_requested approval_decided approval_expired)

  @doc false
  def reject(caller, operation_id, id, code, execution_id \\ nil)
      when code in [:unavailable, :invalid_input, :approval_required, :limit_exceeded] do
    identity =
      case Policy.identity(caller) do
        {:ok, fields} -> fields
        :error -> %{}
      end

    metadata = %{
      "operation_id" => if(Capability.operation_id?(operation_id), do: operation_id),
      "correlation_id" => id,
      "code" => Atom.to_string(code)
    }

    with {:ok, _} <- append(identity, "capability_denied", link(metadata, execution_id)),
         do: {:error, code}
  end

  @doc false
  def intent(context, %{effects: :read_only} = descriptor) do
    metadata = intent_metadata(context, descriptor)
    append(context, "capability_intent", metadata)
  end

  defp link(metadata, nil), do: metadata
  defp link(metadata, id), do: Map.put(metadata, "execution_id", id)

  @doc false
  def intent_metadata(context, descriptor) do
    %{
      "operation_id" => descriptor.operation_id,
      "contract_version" => descriptor.contract_version,
      "correlation_id" => context.correlation_id,
      "decision" => "allow"
    }
    |> link(context[:execution_id])
  end

  @doc false
  def finish(%Entry{kind: "capability_intent"} = intent, outcome) do
    with {:ok, _} <- commit(outcome_attrs(intent, outcome)) do
      if outcome == :revoked, do: {:error, :unavailable}, else: outcome
    end
  end

  defp outcome_attrs(intent, outcome) do
    metadata =
      intent
      |> Journal.metadata()
      |> Map.take([
        "operation_id",
        "contract_version",
        "correlation_id",
        "approval_id",
        "execution_id"
      ])
      |> Map.put("intent_sequence", intent.sequence)
      |> Map.put("code", code(outcome))

    attrs(intent, "capability_outcome", metadata)
  end

  # Startup only. No registered handler exists yet and a journal intent alone
  # cannot prove whether its effect happened. Never replay the operation.
  @doc false
  def reconcile do
    if Process.whereis(ExOS.DispatchWorkers) do
      {:error, :dispatch_active}
    else
      reconcile_after(0)
    end
  end

  defp reconcile_after(cursor) do
    case Journal.Writer.run(fn -> recover_batch(cursor) end) do
      {:ok, :done} -> :ok
      {:ok, next} -> reconcile_after(next)
      {:error, _} -> {:error, :journal_unavailable}
    end
  end

  defp recover_batch(cursor) do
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

  defp code(:revoked), do: "revoked"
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

  defp append(identity, kind, metadata) do
    commit(attrs(identity, kind, metadata))
  end

  defp commit(%{metadata: %{"execution_id" => _}} = attrs) do
    Journal.Writer.run(fn -> append_and_project(attrs) end)
  end

  defp commit(attrs), do: Journal.append(attrs)

  defp append_and_project(attrs), do: append_and_project(attrs, System.os_time(:millisecond))

  @doc false
  def append_and_project(attrs, now) do
    attrs = bind_step(attrs)

    with {:ok, entry} <- Journal.append_in_transaction(attrs, now),
         :ok <- Execution.project(entry, attrs.metadata) do
      {:ok, entry}
    end
  end

  defp bind_step(%{metadata: %{"execution_id" => id}} = attrs) do
    record = Projection.checked(Execution, id)
    put_in(attrs, [:metadata, "step_id"], record.step_id)
  end

  defp bind_step(attrs), do: attrs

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
    with true <- Policy.audit_reader?(caller),
         {:ok, id} <- UUIDv7.cast(correlation_id) do
      history(caller.target, id)
    else
      _ -> {:error, :unavailable}
    end
  end

  def lookup(_, _), do: {:error, :unavailable}

  defp history(target, id) do
    query =
      from e in Entry,
        where:
          e.target == ^target and e.kind in @kinds and
            fragment("json_extract(?, '$.correlation_id')", e.metadata) == ^id,
        order_by: e.sequence,
        limit: 3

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
        ~w(correlation_id operation_id contract_version decision intent_sequence code approval_id plan_sha256 expires_at request_sequence decision_sequence recovery execution_id)
      )

    entry
    |> Map.take([:sequence, :recorded_at, :kind, :target, :principal, :gateway])
    |> Map.put(:metadata, metadata)
  end
end
