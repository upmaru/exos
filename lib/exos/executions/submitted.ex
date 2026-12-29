defmodule ExOS.Executions.Submitted do
  @moduledoc """
  Records what is known about a governed write that a provider may have got.

  The answer to the submission and every later look at the receipt come here. Each write of
  the journal checks first what the execution is, so it does not matter which of them is
  first, or that both say the same.

  | The provider's receipt | Journal | Execution |
  | --- | --- | --- |
  | `claimed` | nothing | `running` |
  | `accepted` | `capability_accepted` with the native operation ID, once | `running` |
  | `completed` | `capability_outcome` | `succeeded` or `failed`, as its result says |
  | `not_submitted` | `capability_outcome` | `not_submitted`, `provider_refused` |
  | `indeterminate` | `capability_outcome` | `indeterminate` |

  Once the journal has a native operation ID, a receipt ends the execution only if it names
  exactly that one. Without an ID, with a malformed one or with another one it changes
  nothing, and the provider is asked again.

  `indeterminate` holds until a receipt of this very step says how it ended, however late
  that is. Then a `capability_reconciled` corrects the outcome, once.
  """
  import Ecto.Query, only: [from: 2]

  alias ExOS.Capability.Audit
  alias ExOS.Executions.Execution
  alias ExOS.{Journal, Repo}
  alias ExOS.Journal.{Content, Entry, Projection}
  alias ExOS.Providers.Writes

  # Until then the content of the execution, and all that is newer, stays in the journal.
  @give_up_ms :timer.hours(24)

  @type answer :: {:receipt, map()} | {:void, String.t()} | :not_found | :unknown

  @doc """
  The writes that a provider may have got and whose end is not recorded, oldest first, as
  the sequences of their intents. An intent without a provider belongs to an operation of
  ExOS core.
  """
  @spec open() :: [pos_integer()]
  def open do
    # The states are written out, so that SQLite can use the partial index of each.
    from(x in sent(), where: x.current_state == "running", select: x.intent_sequence)
    |> Repo.all()
  end

  @doc "The entries of these intents, oldest first."
  @spec intents([pos_integer()]) :: [Entry.t()]
  def intents(sequences) do
    from(e in Entry, where: e.sequence in ^sequences, order_by: e.sequence) |> Repo.all()
  end

  @doc "The writes with an intent after `sequence` whose end the provider may still know."
  @spec unresolved(non_neg_integer(), pos_integer()) :: [Entry.t()]
  def unresolved(sequence, limit) do
    from([x, e] in sent(),
      where: x.current_state == "indeterminate" and x.intent_sequence > ^sequence,
      limit: ^limit,
      select: e
    )
    |> Repo.all()
  end

  defp sent do
    from x in Execution,
      join: e in Entry,
      on: e.sequence == x.intent_sequence,
      where: x.governed == "write",
      where: fragment("json_extract(?, '$.provider') IS NOT NULL", e.metadata),
      order_by: x.intent_sequence
  end

  @doc "Asks for the receipt of such a write and records what it says."
  @spec follow(Entry.t(), pos_integer()) :: :open | :ended | {:error, term()}
  def follow(%Entry{} = intent, timeout) do
    m = Journal.metadata(intent)
    asked_at = System.os_time(:millisecond)
    id = Writes.receipt_id(m["execution_id"], m["step_id"])
    from = %{provider: m["provider"]["id"], target: intent.target, id: id}
    record(intent, Writes.receipt(from, timeout), asked_at)
  end

  @doc "Records an answer. `asked_at` is when the provider was asked."
  @spec record(Entry.t(), answer(), integer()) :: :open | :ended | {:error, term()}
  def record(%Entry{kind: "capability_intent"} = intent, answer, asked_at) do
    case known(answer, intent, asked_at) do
      :open -> wait(intent)
      {:accepted, id} -> with :open <- accept(intent, id), do: wait(intent)
      {:receipt, native, ended} -> finish(intent, ended, &(&1 in [nil, native]))
      ended -> finish(intent, ended)
    end
  end

  defp wait(intent), do: if(given_up?(intent), do: finish(intent, :indeterminate), else: :open)

  # A provider starts nothing after the deadline of the submission. If it has no receipt
  # then, it never got the step or lost its records. Nobody can say which.
  defp known(:not_found, intent, asked_at) do
    %{"provider" => %{"submit_by" => submit_by}} = Journal.metadata(intent)
    if asked_at > submit_by, do: :indeterminate, else: :open
  end

  defp known({:void, reason}, _, _), do: {:void, reason}
  defp known(:unknown, _, _), do: :open

  defp known({:receipt, receipt}, intent, _) do
    with true <- about?(receipt, intent), ended when is_tuple(ended) <- stage(receipt) do
      if match?({:accepted, _}, ended), do: ended, else: {:receipt, native(receipt), ended}
    else
      _ -> :open
    end
  end

  # Only the receipt of this step, from where the plan was sent, is evidence about it.
  defp about?(receipt, intent) do
    %{"provider" => provider} = m = Journal.metadata(intent)
    fields = ~w(execution_id step_id operation_id contract_version)

    receipt["id"] == Writes.receipt_id(m["execution_id"], m["step_id"]) and
      Map.take(receipt, fields) == Map.take(m, fields) and
      receipt["generation"] == provider["generation"] and receipt["target"] == intent.target
  end

  defp stage(%{"stage" => "accepted"} = receipt) do
    case native(receipt) do
      nil -> :open
      id -> {:accepted, id}
    end
  end

  # `completed` says only that the end is known. The result says which end.
  defp stage(%{"stage" => "completed", "result" => %{"status" => status} = result} = receipt)
       when status in ["completed", "failed"],
       do: {:completed, status, result, native(receipt)}

  defp stage(%{"stage" => "not_submitted", "native_ref" => nil}), do: {:void, "provider_refused"}

  defp stage(%{"stage" => stage} = receipt)
       when stage in ["completed", "not_submitted", "indeterminate"],
       do: {:indeterminate, native(receipt)}

  defp stage(_), do: :open

  # Only the ID. The rest of the reference can name the project.
  defp native(%{"native_ref" => %{"operation_id" => id}}),
    do: if(Execution.native_operation_id?(id), do: id)

  defp native(_), do: nil

  defp given_up?(intent),
    do: System.os_time(:millisecond) - intent.recorded_at > @give_up_ms

  defp accept(intent, id) do
    write(intent, fn
      %{native_operation_id: nil} -> {"capability_accepted", %{"native_operation_id" => id}, nil}
      _ -> nil
    end)
    |> result(:open)
  end

  # `same?` says whether the evidence is about the native operation that the journal knows, or
  # `nil` if it knows none. Only a receipt can be about another one.
  defp finish(intent, ended, same? \\ fn _ -> true end)

  defp finish(intent, :indeterminate, same?), do: finish(intent, {:indeterminate, nil}, same?)

  defp finish(intent, {:indeterminate, native}, same?) do
    entry = &outcome(&1, native, %{"code" => "indeterminate"}, nil)
    write(intent, entry, same?) |> ended(intent)
  end

  defp finish(intent, {:void, reason}, same?) do
    void = %{"code" => "revoked", "submitted" => false, "reason" => reason}

    entry = fn
      %{native_operation_id: nil} = execution -> outcome(execution, nil, void, nil)
      # The provider had said before that its backend took the work.
      execution -> outcome(execution, nil, %{"code" => "indeterminate"}, nil)
    end

    write(intent, entry, same?) |> ended(intent)
  end

  # The result can hold what the backend said about the instance, so it is only sealed. If
  # that is impossible now, the end is still recorded.
  defp finish(intent, {:completed, status, result, native}, same?) do
    code = %{"code" => if(status == "completed", do: "ok", else: "failed")}

    save = fn fields, content ->
      write(intent, &outcome(&1, native, fields, content), same?)
    end

    with {:error, :reader_key_unavailable} <-
           result |> Jason.encode!() |> Content.with_sealed(&save.(code, &1)) do
      save.(Map.put(code, "withheld", "reader_key_unavailable"), nil)
    end
    |> ended(intent)
  end

  # What is not about this operation says nothing about its end.
  defp ended({:ok, :other_operation}, intent), do: wait(intent)
  defp ended(saved, _), do: result(saved, :ended)

  defp outcome(execution, native, fields, content) do
    known = execution.native_operation_id || native
    fields = if known, do: Map.put(fields, "native_operation_id", known), else: fields
    {"capability_outcome", fields, content}
  end

  defp result({:ok, _}, state), do: state
  defp result(error, _), do: error

  # `entry` gets the execution, unless its end is known, and returns what is to be recorded.
  # Another answer can have brought the ID of the operation meanwhile, so it is compared here.
  defp write(intent, entry, same? \\ fn _ -> true end) do
    %{"execution_id" => id} = Journal.metadata(intent)

    Journal.Writer.run(fn ->
      with %Execution{current_state: state} = execution
           when state in ["running", "indeterminate"] <- Projection.checked(Execution, id),
           {:same, true} <- {:same, same?.(execution.native_operation_id)},
           {kind, fields, content} <- execution |> entry.() |> correct(execution) do
        Audit.progress(intent, kind, fields, content)
      else
        {:same, false} -> {:ok, :other_operation}
        _ -> {:ok, nil}
      end
    end)
  end

  # What was `indeterminate` stays so until its end is known.
  defp correct({"capability_outcome", %{"code" => code} = fields, content}, %{
         current_state: "indeterminate",
         journal_sequence: sequence
       })
       when code != "indeterminate",
       do: {"capability_reconciled", Map.put(fields, "outcome_sequence", sequence), content}

  defp correct({_, _, _}, %{current_state: "indeterminate"}), do: nil
  defp correct(entry, _), do: entry
end
