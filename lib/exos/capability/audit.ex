defmodule ExOS.Capability.Audit do
  @moduledoc """
  Durable metadata for local capability dispatch. Entries include operation
  identifiers, plan digests, decisions and stable outcome codes. Arguments,
  results and diagnostics stay out of journal metadata.
  """

  import Ecto.Query

  alias ExOS.Capability
  alias ExOS.Capability.Policy
  alias ExOS.Journal
  alias ExOS.Journal.Entry
  alias ExOS.{Repo, UUIDv7}

  @kinds ~w(capability_denied capability_intent capability_outcome approval_requested approval_decided approval_expired)

  @doc false
  def reject(caller, operation_id, id, code)
      when code in [:unavailable, :invalid_input, :approval_required] do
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

    with {:ok, _} <- append(identity, "capability_denied", metadata), do: {:error, code}
  end

  @doc false
  def intent(context, %{effects: :read_only} = descriptor) do
    append(context, "capability_intent", intent_metadata(context, descriptor))
  end

  @doc false
  def intent_metadata(context, descriptor) do
    %{
      "operation_id" => descriptor.operation_id,
      "contract_version" => descriptor.contract_version,
      "correlation_id" => context.correlation_id,
      "decision" => "allow"
    }
  end

  @doc false
  def finish(%Entry{kind: "capability_intent"} = intent, outcome) do
    metadata =
      intent
      |> Journal.metadata()
      |> Map.take(["operation_id", "contract_version", "correlation_id", "approval_id"])
      |> Map.put("intent_sequence", intent.sequence)
      |> Map.put("code", code(outcome))

    with {:ok, _} <- append(intent, "capability_outcome", metadata) do
      if outcome == :revoked, do: {:error, :unavailable}, else: outcome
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
              :indeterminate,
              :approval_required
            ],
       do: Atom.to_string(reason)

  defp append(identity, kind, metadata) do
    identity
    |> Map.take([:gateway, :principal, :target])
    |> Map.merge(%{kind: kind, metadata: metadata})
    |> Journal.append()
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
        ~w(correlation_id operation_id contract_version decision intent_sequence code approval_id plan_sha256 expires_at request_sequence decision_sequence)
      )

    entry
    |> Map.take([:sequence, :recorded_at, :kind, :target, :principal, :gateway])
    |> Map.put(:metadata, metadata)
  end
end
