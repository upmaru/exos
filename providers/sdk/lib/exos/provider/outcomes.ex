defmodule ExOS.Provider.Outcomes do
  @moduledoc """
  The outcomes of routed requests, kept on disk until ExOS has them.

  An outcome names the journal sequence of its admission, the HTTP status (`nil` if
  there was no answer) and the resource it made, if any. It has no other field, so a
  request's contents cannot end up here.

  At most `:limit` outcomes are kept. The ones after that are counted in a gap
  record, which ExOS journals in their place. An outcome that cannot be written, for
  example because the disk is full, is counted in memory. That gap is written with the
  next record that can be, and the store tries again every few seconds.

  Each start of the provider is a record too, with a random ID. It comes after everything
  that is left from before, so ExOS can tell which requests a crash has interrupted. Only
  the newest start is kept, because it says the same about all of them.
  """
  use GenServer
  require Logger
  alias ExOS.Provider.{Database, Observer}

  # AUTOINCREMENT never reuses an ID, so a late acknowledgement removes nothing new.
  # `sequence` is the first one of a gap, and `at` the end of an outcome or the start.
  @schema """
  CREATE TABLE outcomes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    type TEXT NOT NULL,
    sequence INTEGER,
    last_sequence INTEGER,
    count INTEGER,
    status INTEGER,
    resource TEXT,
    start TEXT,
    at INTEGER NOT NULL
  ) STRICT
  """
  @fields [:sequence, :last_sequence, :count, :status, :resource, :start]
  # A record has less than 1 KiB, so a batch is far below what ExOS takes at once.
  @batch 100
  @retry_ms 5_000
  @max_sequence 9_007_199_254_740_991
  # As ExOS checks it. It would journal a gap for a record with any other resource.
  @resource ~r/\A[A-Za-z0-9._:-]{1,256}\z/

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc "The largest journal sequence that ExOS uses."
  def max_sequence, do: @max_sequence

  @doc """
  Keeps an outcome. After `:ok` it is on disk, or counted in a gap on disk. After
  `{:error, :not_stored}` it is only counted in memory.
  """
  @spec report(GenServer.server(), pos_integer(), 100..599 | nil, String.t() | nil) ::
          :ok | {:error, :not_stored}
  def report(server, sequence, status, resource \\ nil)
      when sequence in 1..@max_sequence and (is_nil(status) or status in 100..599) and
             (is_nil(resource) or is_binary(resource)) do
    unless is_nil(resource) or resource =~ @resource,
      do: raise(ArgumentError, "not a resource ID")

    GenServer.call(server, {:report, sequence, status, resource})
  end

  @doc "The oldest records that ExOS has not acknowledged."
  @spec pending(GenServer.server()) :: [map()]
  def pending(server), do: GenServer.call(server, :pending)

  @doc "Forgets every record up to `id`."
  @spec acknowledge(GenServer.server(), integer()) :: :ok
  def acknowledge(server, id), do: GenServer.call(server, {:acknowledge, id})

  @impl true
  def init(opts) do
    db = Database.open!(Path.join(opts[:directory], "outcomes.sqlite3"), @schema, 2)
    # Any of these may have been sent before the restart.
    [[sent]] = Database.query!(db, "SELECT coalesce(max(id), 0) FROM outcomes")

    state = %{
      db: db,
      limit: Keyword.get(opts, :limit, 10_000),
      observers: opts[:observers],
      sent: sent,
      acknowledged: 0,
      # What is not on disk yet: this start, and the range and number of lost outcomes.
      start: %{start: Base.url_encode64(:crypto.strong_rand_bytes(18)), at: now()},
      lost: nil,
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      retry: nil
    }

    # A full disk must not keep the provider from starting.
    {_, state} = store(state, fn -> :ok end)
    {:ok, state}
  end

  @impl true
  def handle_call({:report, sequence, status, resource}, _, state) do
    case store(state, fn -> outcome(state, sequence, status, resource) end) do
      {:ok, state} ->
        Observer.publish(state.observers, :outcomes)
        {:reply, :ok, state}

      {error, state} ->
        {:reply, error, %{state | lost: lost(state.lost, sequence)}}
    end
  end

  def handle_call(:pending, _, state) do
    rows =
      Database.query!(
        state.db,
        """
        SELECT id, type, at, #{Enum.join(@fields, ", ")} FROM outcomes
        WHERE id > ?1 ORDER BY id LIMIT #{@batch}
        """,
        [state.acknowledged]
      )

    sent = Enum.reduce(rows, state.sent, fn [id | _], sent -> max(id, sent) end)
    {:reply, Enum.map(rows, &render/1), %{state | sent: sent}}
  end

  def handle_call({:acknowledge, id}, _, state) do
    id = min(id, state.sent)

    try do
      Database.query!(state.db, "DELETE FROM outcomes WHERE id <= ?1", [id])
    rescue
      # The next acknowledgement removes it, or ExOS gets it again after a restart.
      error in Database.Error ->
        Logger.error("An outcome could not be removed: #{error.message}")
    end

    {:reply, :ok, %{state | acknowledged: max(id, state.acknowledged)}}
  end

  # ExOS may be connected and wait, with nothing that would write the rest.
  @impl true
  def handle_info(:retry, state) do
    state = %{state | retry: nil}

    with true <- state.start != nil or state.lost != nil,
         {:ok, state} <- store(state, fn -> :ok end) do
      Observer.publish(state.observers, :outcomes)
      {:noreply, state}
    else
      false -> {:noreply, state}
      {_, state} -> {:noreply, state}
    end
  end

  # Writes what is not on disk yet and then what `fun` adds, or nothing of it.
  defp store(state, fun) do
    Database.transaction!(state.db, fn ->
      if state.start do
        Database.query!(state.db, "DELETE FROM outcomes WHERE type = 'start'")
        insert(state.db, "start", state.start)
      end

      if state.lost, do: insert(state.db, "gap", state.lost)
      fun.()
    end)

    {:ok, %{state | start: nil, lost: nil}}
  rescue
    error in Database.Error ->
      Logger.error("Outcomes cannot be stored: #{error.message}")
      retry = state.retry || Process.send_after(self(), :retry, state.retry_ms)
      {{:error, :not_stored}, %{state | retry: retry}}
  end

  defp lost(nil, sequence), do: %{sequence: sequence, last_sequence: sequence, count: 1}

  defp lost(%{sequence: first, last_sequence: last, count: count}, sequence),
    do: %{sequence: min(first, sequence), last_sequence: max(last, sequence), count: count + 1}

  defp outcome(state, sequence, status, resource) do
    # One that is acknowledged may still be there, if it could not be removed.
    [[kept]] =
      Database.query!(
        state.db,
        "SELECT count(*) FROM outcomes WHERE type = 'outcome' AND id > ?1",
        [state.acknowledged]
      )

    if kept < state.limit,
      do: insert(state.db, "outcome", %{sequence: sequence, status: status, resource: resource}),
      else: extend_gap(state, sequence)
  end

  # A gap that was sent is left alone, or ExOS would count its outcomes twice.
  defp extend_gap(state, sequence) do
    case Database.query!(state.db, "SELECT id, type FROM outcomes ORDER BY id DESC LIMIT 1") do
      [[id, "gap"]] when id > state.sent ->
        Database.query!(
          state.db,
          """
          UPDATE outcomes SET sequence = min(sequence, ?2),
            last_sequence = max(last_sequence, ?2), count = count + 1
          WHERE id = ?1
          """,
          [id, sequence]
        )

      _ ->
        insert(state.db, "gap", lost(nil, sequence))
    end
  end

  defp insert(db, type, fields) do
    Database.query!(
      db,
      """
      INSERT INTO outcomes (type, at, #{Enum.join(@fields, ", ")})
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
      """,
      [type, Map.get_lazy(fields, :at, &now/0) | Enum.map(@fields, &fields[&1])]
    )
  end

  defp render([id, type, at | values]),
    do: Map.merge(%{"type" => type, "id" => id}, render(type, at, values))

  defp render("outcome", at, [sequence, _, _, status, resource, _]),
    do: %{"sequence" => sequence, "status" => status, "resource" => resource, "ended_at" => at}

  defp render("gap", at, [first, last, count | _]),
    do: %{"first_sequence" => first, "last_sequence" => last, "count" => count, "ended_at" => at}

  defp render("start", at, values), do: %{"start" => List.last(values), "started_at" => at}

  defp now, do: System.system_time(:millisecond)
end
