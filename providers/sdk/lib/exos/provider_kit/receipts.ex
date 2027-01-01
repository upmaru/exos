defmodule ExOS.ProviderKit.Receipts do
  @moduledoc """
  The replay guard: a durable receipt for every step, claimed before its submission.

  A receipt's stage is one of:

    * `claimed` - the submission is running and may have reached the backend;
    * `accepted` - the backend gave a native reference, the end is not observed yet;
    * `completed` - the native outcome was observed;
    * `not_submitted` - the backend took no effect. The receipt is spent all the same;
    * `indeterminate` - the backend may have taken effect.

  A receipt found `claimed` at start becomes `indeterminate`: nothing can tell how far
  the earlier process came. The same happens when the process that claimed it ends
  without recording an outcome.

  The *guard* is an ID that is new at every start. ExOS names it in a submission, as
  it was when the step's plan was made. A receipt can be claimed only under the
  current guard, so a step admitted before a restart, a restored state directory or a
  replaced provider can be looked up but never submitted. Without this, a store that
  lost a receipt would accept that step again.

  Receipts are kept forever. They are small, and removing one needs a rule for when
  ExOS can no longer name it.
  """
  use GenServer
  require Logger
  alias ExOS.ProviderKit.{Database, Digest, Observer}

  @schema """
  CREATE TABLE receipts (
    id TEXT PRIMARY KEY,
    content TEXT NOT NULL,
    execution_id TEXT NOT NULL,
    step_id TEXT NOT NULL,
    target TEXT NOT NULL,
    generation TEXT NOT NULL,
    operation_id TEXT NOT NULL,
    contract_version TEXT NOT NULL,
    plan_digest TEXT NOT NULL,
    stage TEXT NOT NULL,
    native_ref TEXT,
    result TEXT,
    error TEXT,
    claimed_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  ) STRICT
  """
  @columns ~w(id execution_id step_id target generation operation_id contract_version plan_digest stage native_ref result error claimed_at updated_at)
  @select "SELECT #{Enum.join(@columns, ", ")} FROM receipts WHERE id = ?1"
  @claimed ~w(execution_id step_id target generation operation_id contract_version plan_digest)
  @json ~w(native_ref result error)

  @type receipt :: %{String.t() => term()}

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc "The receipt ID of a step. ExOS derives it the same way to recover a lost answer."
  @spec id(String.t(), String.t()) :: String.t()
  def id(execution_id, step_id), do: Digest.of([execution_id, step_id])

  @doc "The current guard."
  def guard(server), do: GenServer.call(server, :guard)

  @doc """
  Claims a step for the calling process. Only the first call for a step gets
  `:claimed` and may submit.

  A repeat with the same content gets the receipt as it is now.
  """
  @spec claim(GenServer.server(), map(), String.t()) ::
          {:claimed, receipt()}
          | {:existing, receipt()}
          | {:error, :receipt_conflict | :guard_mismatch | :guard_unavailable}
  def claim(server, submission, guard) do
    # Only the hash leaves the caller, so the plan is in no crash report of this process.
    row = Map.take(submission, @claimed)
    id = id(submission["execution_id"], submission["step_id"])
    GenServer.call(server, {:claim, id, Digest.of(submission), row, guard})
  end

  @doc "Records what is known now. A finished receipt never changes."
  @spec record(GenServer.server(), String.t(), map()) ::
          {:ok, receipt()} | {:error, :guard_unavailable}
  def record(server, id, changes), do: GenServer.call(server, {:record, id, changes})

  @spec fetch(GenServer.server(), String.t()) ::
          {:ok, receipt()} | {:error, :not_found | :guard_unavailable}
  def fetch(server, id), do: GenServer.call(server, {:fetch, id})

  @doc "The IDs of the receipts whose work was accepted and has no observed end."
  @spec accepted(GenServer.server()) :: {:ok, [String.t()]} | {:error, :guard_unavailable}
  def accepted(server), do: GenServer.call(server, :accepted)

  @impl true
  def init(opts) do
    db = Database.open!(Path.join(opts[:directory], "receipts.sqlite3"), @schema, 1)

    Database.query!(
      db,
      "UPDATE receipts SET stage = 'indeterminate', updated_at = ?1 WHERE stage = 'claimed'",
      [now()]
    )

    guard = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    {:ok, %{db: db, guard: guard, observers: opts[:observers], claimants: %{}}}
  end

  @impl true
  def handle_call(:guard, _, state), do: {:reply, state.guard, state}

  def handle_call(request, {pid, _}, state) do
    case handle(request, state) do
      {:claimed, receipt} = reply ->
        claimants = Map.put(state.claimants, Process.monitor(pid), receipt["id"])
        {:reply, reply, %{state | claimants: claimants}}

      reply ->
        {:reply, reply, state}
    end
  rescue
    error in Database.Error ->
      Logger.error("The replay guard failed: #{error.message}")
      {:reply, {:error, :guard_unavailable}, state}
  end

  # A claimant that recorded its outcome left nothing claimed, so this changes nothing.
  @impl true
  def handle_info({:DOWN, monitor, :process, _, _}, state) do
    {id, claimants} = Map.pop(state.claimants, monitor)
    abandon(state, id)
    {:noreply, %{state | claimants: claimants}}
  end

  defp abandon(state, id) do
    sql = """
    UPDATE receipts SET stage = 'indeterminate', updated_at = ?2
    WHERE id = ?1 AND stage = 'claimed' RETURNING id
    """

    if Database.query!(state.db, sql, [id, now()]) != [], do: publish(state, read(state.db, id))
  rescue
    # The next start marks it.
    error in Database.Error -> Logger.error("The replay guard failed: #{error.message}")
  end

  defp handle({:claim, id, content, row, guard}, state) do
    case Database.query!(state.db, "SELECT content FROM receipts WHERE id = ?1", [id]) do
      [[^content]] -> {:existing, read(state.db, id)}
      [[_]] -> {:error, :receipt_conflict}
      [] when guard != state.guard -> {:error, :guard_mismatch}
      [] -> {:claimed, insert(state, id, content, row)}
    end
  end

  defp handle({:record, id, changes}, state) do
    Database.query!(
      state.db,
      """
      UPDATE receipts SET stage = ?2, native_ref = coalesce(?3, native_ref), result = ?4,
        error = ?5, updated_at = ?6
      WHERE id = ?1 AND stage NOT IN ('completed', 'not_submitted')
      """,
      [
        id,
        changes.stage,
        encode(changes[:native_ref]),
        encode(changes[:result]),
        encode(changes[:error]),
        now()
      ]
    )

    {:ok, publish(state, read(state.db, id))}
  end

  defp handle({:fetch, id}, state) do
    case read(state.db, id) do
      nil -> {:error, :not_found}
      receipt -> {:ok, receipt}
    end
  end

  defp handle(:accepted, state) do
    rows = Database.query!(state.db, "SELECT id FROM receipts WHERE stage = 'accepted'")
    {:ok, List.flatten(rows)}
  end

  defp insert(state, id, content, row) do
    now = now()

    Database.query!(
      state.db,
      """
      INSERT INTO receipts (id, content, execution_id, step_id, target, generation, operation_id,
        contract_version, plan_digest, stage, claimed_at, updated_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 'claimed', ?10, ?10)
      """,
      [id, content] ++ Enum.map(@claimed, &row[&1]) ++ [now]
    )

    publish(state, read(state.db, id))
  end

  defp read(db, id) do
    case Database.query!(db, @select, [id]) do
      [] -> nil
      [row] -> @columns |> Enum.zip_with(row, &{&1, decode(&1, &2)}) |> Map.new()
    end
  end

  defp publish(state, receipt) do
    Observer.publish(state.observers, {:receipt, receipt})
    receipt
  end

  defp encode(nil), do: nil
  defp encode(value), do: Jason.encode!(value)

  defp decode(column, value) when column in @json and is_binary(value), do: Jason.decode!(value)
  defp decode(_, value), do: value

  defp now, do: System.system_time(:millisecond)
end
