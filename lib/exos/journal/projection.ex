defmodule ExOS.Journal.Projection do
  @moduledoc """
  Reconstruct a single-step receipt or local approval from its ordered events.
  Writes, normal reads and offline recovery use the same checks.
  """
  import Ecto.Query

  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.{Journal, Lifecycle, Repo}
  alias ExOS.Journal.{Cut, Entry}

  @execution ~w(execution_recorded approval_requested capability_intent capability_accepted capability_denied capability_outcome capability_reconciled execution_not_submitted)
  @approval ~w(approval_requested approval_decided approval_expired capability_intent)

  @doc "The record as its events up to `through` give it, by default all of them."
  def load(schema, id, through \\ 9_223_372_036_854_775_807)

  def load(Execution, id, through) do
    from(e in Entry,
      where: fragment("json_extract(?, '$.execution_id')", e.metadata) == ^id,
      where: e.kind in @execution and e.sequence <= ^through,
      order_by: e.sequence,
      limit: 7
    )
    |> Repo.all()
    |> project(Execution)
  end

  def load(Approval, id, through) do
    from(e in Entry,
      where: fragment("json_extract(?, '$.approval_id')", e.metadata) == ^id,
      where: e.kind in @approval and e.sequence <= ^through,
      order_by: e.sequence,
      limit: 5
    )
    |> Repo.all()
    |> project(Approval)
  end

  @doc """
  Moves a checked record inside a write of the journal writer. `append` adds the entry of
  this `kind` and `metadata`, which also name the transition. Eventful checks the state and
  the version first. Then the row gets what replay derives from the entry, so that the two
  cannot differ. Without `{:ok, _}` the whole write has to roll back.
  """
  @spec move(struct(), String.t(), map(), (-> {:ok, Entry.t()} | {:error, term()})) ::
          {:ok, {struct(), Entry.t()}} | {:error, term()}
  def move(%schema{} = record, kind, metadata, append) do
    case Lifecycle.move(record, schema.event(kind, metadata), fn _ -> append.() end) do
      {:ok, {moved, entry}} ->
        next = advance(record, origin(record), entry, Journal.metadata(entry))
        fields = schema.__schema__(:fields) -- [:current_state, :lock_version]
        moved = moved |> Ecto.Changeset.change(Map.take(next, fields)) |> Repo.update!()
        {:ok, {moved, entry}}

      {:error, reason} when reason in [:invalid_transition, :state_changed] ->
        {:error, :journal_unavailable}

      error ->
        error
    end
  end

  # Who asked for it. An execution has that itself, an approval only in its first entry.
  defp origin(%Execution{} = record), do: record
  defp origin(%Approval{request_sequence: sequence}), do: Repo.get!(Entry, sequence)

  def checked(schema, id) do
    # Stream joins may run outside the writer. Pin the receipt and its
    # history to one WAL snapshot. Nested calls reuse the writer transaction.
    {:ok, record} =
      Repo.transaction(
        fn ->
          stored = Repo.get(schema, id)
          verify!(stored, load(schema, id))
          stored
        end,
        mode: :deferred
      )

    record
  end

  @doc "The receipt that holds a dispatch ID, nil, or `:expired` if a cut removed it."
  def dispatch(gateway, dispatch_id) do
    recorded =
      from(e in Entry,
        where: e.gateway == ^gateway,
        where: e.kind == "execution_recorded",
        where: fragment("json_extract(?, '$.dispatch_id')", e.metadata) == ^dispatch_id
      )

    record = Repo.get_by(Execution, gateway: gateway, dispatch_id: dispatch_id)

    case {Repo.one(recorded), record} do
      {nil, nil} ->
        if Cut.dispatched?(gateway, dispatch_id), do: :expired

      {%Entry{} = entry, %Execution{id: id}} ->
        %{"execution_id" => ^id} = Journal.metadata(entry)
        verify!(record, load(Execution, id))
        record

      _ ->
        invalid!()
    end
  end

  def verify!(nil, nil), do: :ok

  def verify!(%schema{} = stored, %schema{} = derived) do
    fields = schema.__schema__(:fields)
    ensure!(Map.take(stored, fields) == Map.take(derived, fields))
  end

  def verify!(_, _), do: invalid!()

  defp project([], _), do: nil

  defp project([initial | rest] = entries, schema) do
    # A write of a provider can have two more: when its backend accepted the work, and when
    # an outcome that was not known got corrected.
    ensure!(length(entries) < if(schema == Execution, do: 7, else: 5))
    Enum.each(entries, &verify_hash!/1)
    record = initial(schema, initial, Journal.metadata(initial))

    Enum.reduce(rest, record, fn event, current ->
      advance(current, initial, event, Journal.metadata(event))
    end)
  end

  defp initial(Execution, %{kind: "execution_recorded"} = entry, m) do
    dispatch = m["dispatch_id"]
    ensure!(is_binary(dispatch) and Regex.match?(~r/\A[A-Za-z0-9._:-]{1,128}\z/, dispatch))
    admission = Repo.get!(Entry, m["admission_sequence"])
    verify_hash!(admission)
    ensure!(admission.sequence < entry.sequence and admission.kind == "routed_request")
    same_actor!(admission, entry)

    %{"method" => "POST", "route" => "context:executions", "body" => %{"sha256" => digest}} =
      Journal.metadata(admission)

    ensure!(is_binary(digest) and digest == m["request_sha256"])

    %Execution{
      id: m["execution_id"],
      step_id: m["step_id"],
      operation_id: m["operation_id"],
      contract_version: m["contract_version"],
      dispatch_id: dispatch,
      request_sha256: digest,
      deadline: m["deadline"],
      governed: governed(m["governed"]),
      journal_sequence: entry.sequence,
      principal: entry.principal,
      gateway: entry.gateway,
      target: entry.target,
      namespace: entry.namespace
    }
  end

  defp initial(Approval, %{kind: "approval_requested"} = entry, m) do
    issued = m["issued_at"]
    # The approval of a recorded write has the ID of its execution.
    ensure!(Map.get(m, "execution_id", m["approval_id"]) == m["approval_id"])

    ensure!(
      is_integer(issued) and issued <= entry.recorded_at and entry.recorded_at < m["expires_at"]
    )

    %Approval{
      id: m["approval_id"],
      plan_sha256: m["plan_sha256"],
      issued_at: issued,
      expires_at: m["expires_at"],
      request_sequence: entry.sequence
    }
  end

  defp advance(%schema{} = record, initial, entry, m) do
    to = Lifecycle.next_state(record, schema.event(entry.kind, m))
    ensure!(is_binary(to))
    record = apply_entry(record, initial, entry, m)
    %{record | current_state: to, lock_version: record.lock_version + 1}
  end

  # What the entry has to say about the record before it, and what it adds to it.
  defp apply_entry(%Execution{} = record, initial, entry, m) do
    same_actor!(initial, entry)
    same_namespace!(initial, entry)
    ensure!(Map.get(m, "step_id", record.step_id) == record.step_id)

    %{
      record
      | outcome_code: outcome(record, entry.kind, m),
        reason: Execution.reason(entry.kind, m),
        intent_sequence: intent(record, entry),
        native_operation_id: native(record, m),
        journal_sequence: entry.sequence
    }
  end

  defp apply_entry(%Approval{} = record, initial, entry, m) do
    ensure!(entry.target == initial.target)
    same_namespace!(initial, entry)
    approval(record, initial, entry, m)
  end

  defp intent(_, %{kind: "capability_intent", sequence: sequence}), do: sequence
  defp intent(record, _), do: record.intent_sequence

  # Once it is known, every later entry has to name the same one.
  defp native(%{native_operation_id: known}, m) do
    id = m["native_operation_id"]
    ensure!(is_nil(known) or known == id)
    ensure!(is_nil(id) or Execution.native_operation_id?(id))
    id
  end

  defp outcome(r, "execution_not_submitted", m) do
    ensure!(r.deadline == m["deadline"])
    nil
  end

  # A refused governed write ends as `not_submitted`, never as `denied`.
  defp outcome(r, "capability_denied", %{"code" => code}) do
    ensure!(r.governed != "write")
    code
  end

  defp outcome(r, "approval_requested", m) do
    ensure!(r.governed == "write" and same_operation?(r, m))
    nil
  end

  defp outcome(r, "capability_intent", m) do
    # Before `advance` sets the new state. A governed write runs only after it waited.
    ensure!(r.governed != "write" or r.current_state == "awaiting_approval")
    ensure!(same_operation?(r, m))
    nil
  end

  defp outcome(r, "capability_accepted", m) do
    ensure!(r.governed == "write" and r.journal_sequence == m["intent_sequence"])
    ensure!(is_binary(m["native_operation_id"]))
    nil
  end

  # A correction, which says what it corrects. Only a write has one.
  defp outcome(r, "capability_reconciled", m) do
    ensure!(r.governed == "write" and r.current_state == "indeterminate")
    ensure!(r.intent_sequence == m["intent_sequence"])
    ensure!(r.journal_sequence == m["outcome_sequence"])
    if m["submitted"] == false, do: not_taken!(m), else: m["code"]
  end

  defp outcome(r, "capability_outcome", %{"submitted" => false} = m) do
    ensure!(r.governed == "write" and r.journal_sequence == m["intent_sequence"])
    not_taken!(m)
  end

  defp outcome(r, "capability_outcome", %{"intent_sequence" => intent, "code" => code}) do
    ensure!(r.current_state == "running" and r.intent_sequence == intent)
    if code == "revoked", do: "unavailable", else: code
  end

  # Work that has an ID at the backend was submitted, whatever a later entry says. `native/2`
  # refuses an entry that leaves a known ID out. So here it is enough that this one has none.
  defp not_taken!(m) do
    ensure!(is_nil(m["native_operation_id"]) and is_binary(m["reason"]))
    nil
  end

  defp same_operation?(r, m),
    do: m["operation_id"] == r.operation_id and m["contract_version"] == r.contract_version

  # Decided when the write was recorded, so it still holds if the operation goes away.
  defp governed(kind) when kind in [nil, "read", "write"], do: kind

  defp approval(r, initial, %{kind: "approval_decided"} = e, m) do
    ensure!(m["request_sequence"] == r.request_sequence and m["plan_sha256"] == r.plan_sha256)
    ensure!(e.principal != initial.principal)

    %{
      r
      | decision_sequence: e.sequence,
        approver_gateway: e.gateway,
        approver_principal: e.principal
    }
  end

  defp approval(r, _, %{kind: "approval_expired"} = e, m) do
    ensure!(m["request_sequence"] == r.request_sequence and m["expires_at"] == r.expires_at)
    %{r | expiry_sequence: e.sequence}
  end

  defp approval(r, initial, %{kind: "capability_intent"} = e, m) do
    same_actor!(initial, e)
    ensure!(m["plan_sha256"] == r.plan_sha256 and m["decision_sequence"] == r.decision_sequence)
    %{r | intent_sequence: e.sequence}
  end

  defp verify_hash!(entry), do: ensure!(Journal.valid?(entry))

  defp same_actor!(a, b),
    do: ensure!(a.gateway == b.gateway and a.principal == b.principal and a.target == b.target)

  # Every entry of a record belongs where its first one does. So an entry that leaves the
  # namespace out, or names another, cannot move the record, and its write is undone.
  defp same_namespace!(a, b), do: ensure!(a.namespace == b.namespace)

  defp ensure!(true), do: :ok
  defp ensure!(_), do: invalid!()
  defp invalid!, do: raise("journal projection mismatch")
end
