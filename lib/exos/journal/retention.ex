defmodule ExOS.Journal.Retention do
  @moduledoc """
  Keeps the journal within its configured limits and the disk above its floor.

  Sealed content goes first, oldest first: what is older than its age limit, then what
  exceeds the budget, then, on a disk below the floor, whatever is left. Each removal
  is journaled in the same transaction, and the entry keeps its digest. Content of work
  that is still open stays, and everything after it.

  Entries go only past the metadata age limit and only through `ExOS.Journal.Cut`, so
  a gateway has to acknowledge each cut. Without one they stay, and once the disk
  reaches the floor ExOS refuses new work.

  Configure limits under this module:

    * `:content_bytes` (1 GiB) and `:content_age_ms` (30 days) for sealed content;
    * `:metadata_age_ms` (365 days) for entries;
    * `:reconciliation_ms` (30 days), for which entries stay after their execution ended,
      whatever their age limit says;
    * `:free_bytes` (512 MiB), the floor. Zero turns the check off.
  """

  use GenServer
  require Logger

  import Ecto.Query

  alias ExOS.{Executions, Journal, Repo}
  alias ExOS.Journal.{Content, Cut, Entry, Signer, Storage, Writer}

  @day 86_400_000
  @defaults %{
    content_bytes: 1_073_741_824,
    content_age_ms: 30 * @day,
    metadata_age_ms: 365 * @day,
    reconciliation_ms: 30 * @day,
    free_bytes: 536_870_912
  }
  @interval :timer.minutes(5)
  @batch 500
  # A gateway has to fetch and verify every entry of a cut.
  @span 50_000
  # How long a submission may wait for space. The next sweep continues.
  @patience_ms 3_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Whether there is room for new work. Prunes eligible content first if there is not.
  Call it outside the journal writer.
  """
  @spec ready() :: :ok | {:error, :storage_low}
  def ready do
    GenServer.call(__MODULE__, :ready, 10_000)
  catch
    :exit, _ -> {:error, :storage_low}
  end

  @doc "Applies every limit now, as the periodic sweep does."
  @spec sweep() :: :ok
  def sweep, do: GenServer.call(__MODULE__, :sweep, :infinity)

  @doc """
  Signs a manifest for the oldest entries past the metadata age limit, for a gateway to
  verify and acknowledge. Changes nothing.
  """
  @spec propose_cut(String.t()) :: {:ok, map()} | {:error, term()}
  def propose_cut(host) do
    with {:ok, first, last} <- expired() do
      # Entries that belong together can be further apart than one usual cut.
      with {:error, :no_eligible_cut} when last > first <- Signer.propose(host, first),
           do: Signer.propose(host, last)
    end
  end

  @doc "Removes the entries of an acknowledged manifest, if they are past their age."
  @spec prune_entries(String.t(), map(), map()) :: {:ok, Entry.t()} | {:error, term()}
  def prune_entries(host, %{"sequence" => sequence} = manifest, acknowledgement) do
    with {:ok, _, last} when sequence <= last <- expired(),
         {:ok, public} <- Signer.public_key() do
      Cut.prune(host, public, manifest, acknowledgement)
    else
      {:ok, _, _} -> {:error, :no_eligible_cut}
      error -> error
    end
  end

  @doc "The limits in force. Raises if one is not a whole number in range."
  @spec limits() :: map()
  def limits do
    limits = Map.merge(@defaults, Map.new(Application.get_env(:exos, __MODULE__, [])))

    unless map_size(limits) == map_size(@defaults) and Enum.all?(limits, &limit?/1) do
      raise ArgumentError, "invalid journal retention limits"
    end

    metadata = max(limits.metadata_age_ms, limits.reconciliation_ms)
    # Content never outlives its entry, or it would keep the entry.
    %{limits | metadata_age_ms: metadata, content_age_ms: min(limits.content_age_ms, metadata)}
  end

  defp limit?({:free_bytes, 0}), do: true
  defp limit?({_, n}), do: is_integer(n) and n > 0

  @impl true
  def init(_) do
    limits()
    schedule()
    {:ok, %{low: false}}
  end

  @impl true
  def handle_call(:ready, _, state) do
    state = check(state, System.monotonic_time(:millisecond) + @patience_ms)
    {:reply, if(state.low, do: {:error, :storage_low}, else: :ok), state}
  end

  def handle_call(:sweep, _, state), do: {:reply, :ok, run(state)}

  @impl true
  def handle_info(:sweep, state) do
    state = run(state)
    schedule()
    {:noreply, state}
  end

  # A late answer of the helper that measures free space.
  def handle_info(_, state), do: {:noreply, state}

  defp schedule, do: Process.send_after(self(), :sweep, @interval)

  defp run(state) do
    # A receipt nobody asks about would otherwise stay open and keep everything after it.
    Executions.close_expired()
    limits = limits()
    prune_all(limits, 0, :infinity)
    check(state, :infinity)
  rescue
    exception ->
      Logger.error("Journal retention failed with #{inspect(exception.__struct__)}")
      state
  end

  defp check(state, deadline) do
    limits = limits()
    transition(state, reclaim(limits, deadline))
  rescue
    exception ->
      Logger.error("Journal storage check failed with #{inspect(exception.__struct__)}")
      %{state | low: true}
  end

  defp reclaim(limits, deadline) do
    with {:ok, missing} when missing > 0 <- Storage.missing(limits.free_bytes) do
      Executions.close_expired()

      case prune_all(limits, missing, deadline) do
        :ok -> Storage.missing(limits.free_bytes)
        error -> error
      end
    end
  end

  defp transition(state, {:ok, 0}), do: report(state, false, "available")
  defp transition(state, {:ok, _}), do: report(state, true, "below_floor")
  defp transition(state, {:error, reason}), do: report(state, true, to_string(reason))

  defp report(%{low: low} = state, low, _), do: state

  defp report(state, low, reason) do
    if low,
      do: Logger.error("Journal storage is low (#{reason}). New work is refused."),
      else: Logger.info("Journal storage has recovered")

    event = if low, do: "storage_low", else: "storage_recovered"
    # On a full disk this fails too. The refusals and the log still say it.
    _ = Journal.append(Journal.maintenance(%{"event" => event, "reason" => reason}))
    %{state | low: low}
  end

  # Removes content batch by batch until the limits hold, `missing` bytes are free,
  # nothing is eligible or the deadline passes.
  defp prune_all(limits, missing, deadline) do
    total = Repo.one(from c in Content, select: sum(fragment("octet_length(?)", c.sealed))) || 0
    prune_all(limits, total, missing, deadline)
  end

  defp prune_all(limits, total, missing, deadline) do
    case Writer.run(fn -> prune(limits, total, missing) end) do
      {:ok, :nothing} ->
        :ok

      {:ok, bytes} ->
        if deadline == :infinity or System.monotonic_time(:millisecond) < deadline,
          do: prune_all(limits, total - bytes, max(missing - bytes, 0), deadline),
          else: :ok

      error ->
        error
    end
  end

  defp prune(limits, total, missing) do
    now = System.os_time(:millisecond)
    state = %{cutoff: now - limits.content_age_ms, excess: total - limits.content_bytes}

    # One reason per batch, so that its entry can name it.
    {batch, _} =
      now
      |> candidates()
      |> Enum.reduce_while({nil, Map.put(state, :missing, missing)}, fn row, {batch, state} ->
        case reason(row, state) do
          reason when is_binary(reason) and (batch == nil or batch.reason == reason) ->
            {:cont, {add(batch, row, reason), take(state, row.bytes)}}

          _ ->
            {:halt, {batch, state}}
        end
      end)

    if batch, do: remove(batch, now), else: {:ok, :nothing}
  end

  defp reason(%{open: true}, _), do: nil
  defp reason(%{recorded_at: at}, %{cutoff: cutoff}) when at < cutoff, do: "age"
  defp reason(_, %{excess: excess}) when excess > 0, do: "budget"
  defp reason(_, %{missing: missing}) when missing > 0, do: "space"
  defp reason(_, _), do: nil

  defp take(state, bytes),
    do: %{state | excess: state.excess - bytes, missing: state.missing - bytes}

  defp add(nil, row, reason),
    do: %{from: row.sequence, through: row.sequence, count: 1, bytes: row.bytes, reason: reason}

  defp add(batch, row, _),
    do: %{
      batch
      | through: row.sequence,
        count: batch.count + 1,
        bytes: batch.bytes + row.bytes
    }

  defp remove(batch, now) do
    metadata = Map.new(batch, fn {key, value} -> {to_string(key), value} end)
    attrs = Journal.maintenance(Map.put(metadata, "event", "content_pruned"))

    with {:ok, _} <- Journal.append_in_transaction(attrs, now) do
      # The trigger allows this only while the entry above is the latest one.
      {count, _} = Repo.delete_all(from c in Content, where: c.journal_sequence <= ^batch.through)
      true = count == batch.count
      {:ok, batch.bytes}
    end
  end

  # The oldest content, and whether the work it belongs to is still open: an execution
  # that has not ended, a local call without an outcome, or a request for approval that
  # can still be used. An indeterminate execution has ended as far as its content goes,
  # because recovery only needs its metadata. Unary + lets SQLite use the index.
  @candidates """
  SELECT c.journal_sequence, octet_length(c.sealed), e.recorded_at,
    EXISTS (SELECT 1 FROM executions AS x WHERE x.current_state IN ('recorded', 'awaiting_approval', 'running')
      AND x.id = json_extract(e.metadata, '$.execution_id'))
    OR EXISTS (SELECT 1 FROM capability_approvals AS a WHERE a.request_sequence = e.sequence
      AND a.intent_sequence IS NULL AND a.expires_at > ?1)
    OR (e.kind = 'capability_intent' AND NOT EXISTS (SELECT 1 FROM journal_entries AS o
      WHERE o.kind = 'capability_outcome'
      AND json_extract(o.metadata, '$.intent_sequence') = +e.sequence))
  FROM journal_contents AS c JOIN journal_entries AS e ON e.sequence = c.journal_sequence
  ORDER BY c.journal_sequence LIMIT ?2
  """

  defp candidates(now) do
    for [sequence, bytes, recorded_at, open] <- Repo.query!(@candidates, [now, @batch]).rows,
        do: %{sequence: sequence, bytes: bytes, recorded_at: recorded_at, open: open == 1}
  end

  # The last entry before the first one that is too young to go.
  defp expired do
    limits = limits()
    cutoff = System.os_time(:millisecond) - limits.metadata_age_ms
    base = Cut.current().sequence

    # Unary + keeps SQLite on the primary key, which starts at the oldest entry.
    young =
      Repo.one(
        from e in Entry,
          where: fragment("+? >= ?", e.recorded_at, ^cutoff),
          order_by: e.sequence,
          limit: 1,
          select: e.sequence
      )

    last = if young, do: young - 1, else: Repo.aggregate(Entry, :max, :sequence) || 0
    if last > base, do: {:ok, min(last, base + @span), last}, else: {:error, :no_eligible_cut}
  end
end
