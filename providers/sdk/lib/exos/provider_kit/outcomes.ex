defmodule ExOS.ProviderKit.Outcomes do
  @moduledoc """
  The outcomes of routed requests and what is recorded of upgraded connections, kept on disk
  until ExOS has them.

  An outcome names the journal sequence of its admission, the HTTP status (`nil` if
  there was no answer) and the resource it made, if any. The bodies of the request and the
  answer are only here if they are sealed to the reader key. This process has that key from
  ExOS, in memory only.

  At most `:content_limit` bytes of sealed bodies and parts are kept, 64 MiB by default. What
  does not fit is left out, and its record says `over_limit`.

  At most `:limit` records are kept. The outcomes, openings and closings after that are
  counted in a gap record, which ExOS journals in their place. A part of a terminal is
  refused then, and the closing counts its bytes. An outcome that cannot be written, for
  example because the disk is full, is counted in memory. That gap is written with the
  next record that can be, and the store tries again every few seconds.

  Each start of the provider is a record too, with a random ID. It comes after everything
  that is left from before, so ExOS can tell which requests a crash has interrupted. Only
  the newest start is kept, because it says the same about all of them.
  """
  use GenServer
  require Logger
  alias ExOS.ProviderKit.{Database, Observer, Seal}

  # AUTOINCREMENT never reuses an ID, so a late acknowledgement removes nothing new.
  # `sequence` is the first one of a gap, and `at` the end of an outcome or the start.
  # `size` is what is sealed in the record. Both bodies are JSON, and so is `stream`, which has
  # everything of an opening, a closing or a part.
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
    at INTEGER NOT NULL,
    size INTEGER NOT NULL,
    request TEXT,
    response TEXT,
    stream TEXT
  ) STRICT
  """
  @fields [:sequence, :last_sequence, :count, :status, :resource, :start] ++
            [:request, :response, :stream]
  @batch 100
  # A batch has at most this many bytes, and a record is much smaller. Without its sealed bodies a record
  # has less than 1 KiB.
  @batch_bytes 1_048_576
  @content_limit 67_108_864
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

  `details` may have the `:resource`, and the bodies `:request` and `:response` as
  `ExOS.ProviderKit.Body.describe/2` returns them. The SDK calls this for every routed request.
  """
  @spec report(GenServer.server(), pos_integer(), 100..599 | nil, map()) ::
          :ok | {:error, :not_stored}
  def report(server, sequence, status, details \\ %{})
      when sequence in 1..@max_sequence and (is_nil(status) or status in 100..599) do
    details = details |> Map.take([:resource, :request, :response])
    GenServer.call(server, {:report, Map.merge(details, %{sequence: sequence, status: status})})
  end

  @doc """
  Keeps the opening, the closing or a part of an upgraded connection. `fields` are those of
  the `stream` record, without its type, sequence and time. An error means what it does for
  `report/4`, but a part is never in a gap. So this waits as long as the disk takes: a part
  that is written later must not be counted as missing.
  """
  @spec stream(GenServer.server(), pos_integer(), map()) :: :ok | {:error, :not_stored}
  def stream(server, sequence, fields) do
    GenServer.call(server, {:stream, sequence, fields}, :infinity)
  catch
    :exit, _ -> {:error, :not_stored}
  end

  @doc "Whether ExOS takes this as the ID of a resource."
  def resource?(id), do: is_binary(id) and id =~ @resource

  @doc """
  Whether a request that changes something can be recorded. After a failed write this tries
  to write again.
  """
  @spec ready(GenServer.server()) :: :ok | {:error, :reader_key_unavailable | :storage_low}
  def ready(server) do
    GenServer.call(server, :ready)
  catch
    :exit, _ -> {:error, :storage_low}
  end

  @doc "The key that ExOS sent last, or nil."
  @spec reader(GenServer.server()) :: Seal.reader() | nil
  def reader(server), do: GenServer.call(server, :reader)

  @doc "As `reader/1`. From now on the caller also gets `{:exos_reader, reader}` for each new one."
  @spec follow_reader(GenServer.server()) :: Seal.reader() | nil
  def follow_reader(server), do: GenServer.call(server, :follow_reader)

  @doc "Keeps the key that ExOS sent. With nil it forgets the last one."
  @spec put_reader(GenServer.server(), Seal.reader() | nil) :: :ok
  def put_reader(server, reader), do: GenServer.call(server, {:put_reader, reader})

  @doc "The oldest records that ExOS has not acknowledged."
  @spec pending(GenServer.server()) :: [map()]
  def pending(server), do: GenServer.call(server, :pending)

  @doc "Forgets every record up to `id`."
  @spec acknowledge(GenServer.server(), integer()) :: :ok
  def acknowledge(server, id), do: GenServer.call(server, {:acknowledge, id})

  @impl true
  def init(opts) do
    db = Database.open!(Path.join(opts[:directory], "outcomes.sqlite3"), @schema, 4)
    # Any of these may have been sent before the restart.
    [[sent]] = Database.query!(db, "SELECT coalesce(max(id), 0) FROM outcomes")

    state = %{
      db: db,
      limit: Keyword.get(opts, :limit, 10_000),
      content_limit: Keyword.get(opts, :content_limit, @content_limit),
      observers: opts[:observers],
      reader: nil,
      followers: %{},
      sent: sent,
      acknowledged: 0,
      # What is not on disk yet: this start, and the range and number of lost outcomes.
      start: %{start: Base.url_encode64(:crypto.strong_rand_bytes(18)), at: now()},
      lost: nil,
      # Whether the last write failed. A part that fails leaves nothing else to write.
      failing: false,
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      retry: nil
    }

    # A full disk must not keep the provider from starting.
    {_, state} = store(state, fn -> :ok end)
    {:ok, state}
  end

  @impl true
  def handle_call(:reader, _, state), do: {:reply, state.reader, state}

  def handle_call(:follow_reader, {pid, _}, state) do
    followers = Map.put(state.followers, Process.monitor(pid), pid)
    {:reply, state.reader, %{state | followers: followers}}
  end

  def handle_call({:put_reader, reader}, _, state) do
    for {_, pid} <- state.followers, do: send(pid, {:exos_reader, reader})
    {:reply, :ok, %{state | reader: reader}}
  end

  def handle_call(:ready, _, %{reader: nil} = state),
    do: {:reply, {:error, :reader_key_unavailable}, state}

  def handle_call(:ready, _, %{failing: false} = state), do: {:reply, :ok, state}

  def handle_call(:ready, _, state) do
    case store(state, fn -> try_write(state.db) end) do
      {:ok, state} ->
        Observer.publish(state.observers, :outcomes)
        {:reply, :ok, state}

      {_, state} ->
        {:reply, {:error, :storage_low}, state}
    end
  end

  def handle_call({:report, outcome}, _, state), do: keep(state, "outcome", outcome)

  def handle_call({:stream, sequence, stream}, _, state),
    do: keep(state, "stream", %{sequence: sequence, stream: stream})

  def handle_call(:pending, _, state) do
    rows =
      Database.query!(
        state.db,
        """
        SELECT id, type, at, #{Enum.join(@fields, ", ")} FROM outcomes
        WHERE id > ?1 AND id <= (
          SELECT max(id) FROM (
            SELECT id, sum(size + 1024) OVER (ORDER BY id) AS total
            FROM (SELECT id, size FROM outcomes WHERE id > ?1 ORDER BY id LIMIT #{@batch})
          ) WHERE total <= #{@batch_bytes}
        ) ORDER BY id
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

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state),
    do: {:noreply, %{state | followers: Map.delete(state.followers, ref)}}

  # ExOS may be connected and wait, with nothing that would write the rest.
  def handle_info(:retry, state) do
    state = %{state | retry: nil}

    with true <- state.failing,
         {:ok, state} <- store(state, fn -> try_write(state.db) end) do
      Observer.publish(state.observers, :outcomes)
      {:noreply, state}
    else
      false -> {:noreply, state}
      {_, state} -> {:noreply, state}
    end
  end

  defp keep(state, type, record) do
    case store(state, fn -> add(state, type, record) end) do
      {:ok, state} ->
        Observer.publish(state.observers, :outcomes)
        {:reply, :ok, state}

      {error, state} ->
        lost = if part?(record), do: state.lost, else: lost(state.lost, record.sequence)
        {:reply, error, %{state | lost: lost}}
    end
  end

  defp part?(record), do: record[:stream]["event"] == "content"

  # Writes what is not on disk yet and then what `fun` adds, or nothing of it. Returns what
  # `fun` returns.
  defp store(state, fun) do
    result =
      Database.transaction!(state.db, fn ->
        if state.start do
          Database.query!(state.db, "DELETE FROM outcomes WHERE type = 'start'")
          insert(state.db, "start", state.start)
        end

        if state.lost, do: insert(state.db, "gap", state.lost)
        fun.()
      end)

    {result, %{state | start: nil, lost: nil, failing: false}}
  rescue
    error in Database.Error ->
      Logger.error("Outcomes cannot be stored: #{error.message}")
      retry = state.retry || Process.send_after(self(), :retry, state.retry_ms)
      {{:error, :not_stored}, %{state | retry: retry, failing: true}}
  end

  # A transaction that changes nothing also succeeds on a full disk. This one writes, and
  # leaves no record.
  defp try_write(db) do
    :ok = insert(db, "try", %{})
    Database.query!(db, "DELETE FROM outcomes WHERE type = 'try'")
    :ok
  end

  defp lost(nil, sequence), do: %{sequence: sequence, last_sequence: sequence, count: 1}

  defp lost(%{sequence: first, last_sequence: last, count: count}, sequence),
    do: %{sequence: min(first, sequence), last_sequence: max(last, sequence), count: count + 1}

  defp add(state, type, record) do
    # One that is acknowledged may still be there, if it could not be removed.
    [[kept, size]] =
      Database.query!(
        state.db,
        """
        SELECT count(*), coalesce(sum(size), 0) FROM outcomes
        WHERE type IN ('outcome', 'stream') AND id > ?1
        """,
        [state.acknowledged]
      )

    cond do
      kept < state.limit ->
        # What waits may exceed a limit that was lowered since.
        insert(state.db, type, fit(record, max(state.content_limit - size, 0)))

      part?(record) ->
        {:error, :not_stored}

      true ->
        extend_gap(state, record.sequence)
    end
  end

  defp fit(%{stream: stream} = record, room) do
    {stream, room} = fit(stream, "request", room)
    {stream, _} = fit(stream, "part", room)
    %{record | stream: stream}
  end

  defp fit(outcome, room) do
    {outcome, room} = fit(outcome, :request, room)
    {outcome, _} = fit(outcome, :response, room)
    outcome
  end

  # Leaves out sealed content that does not fit. The record stays.
  defp fit(record, name, room) do
    case sealed(record[name]) do
      size when size <= room ->
        {record, room - size}

      _ ->
        left_out = %{"length" => record[name]["length"], "omitted" => "over_limit"}
        {Map.put(record, name, left_out), room}
    end
  end

  defp sealed(%{"content" => %{"sealed" => sealed}}), do: byte_size(sealed)
  defp sealed(_), do: 0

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

        :ok

      _ ->
        insert(state.db, "gap", lost(nil, sequence))
    end
  end

  defp insert(db, type, fields) do
    stream = fields[:stream] || %{}
    bodies = [fields[:request], fields[:response], stream["request"], stream["part"]]
    size = bodies |> Enum.map(&sealed/1) |> Enum.sum()
    fields = Map.merge(fields, Map.new([:request, :response, :stream], &{&1, encode(fields[&1])}))

    Database.query!(
      db,
      """
      INSERT INTO outcomes (type, at, size, #{Enum.join(@fields, ", ")})
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
      """,
      [type, Map.get_lazy(fields, :at, &now/0), size | Enum.map(@fields, &fields[&1])]
    )

    :ok
  end

  defp render([id, type, at | values]),
    do: Map.merge(%{"type" => type, "id" => id}, render(type, at, values))

  defp render("outcome", at, [sequence, _, _, status, resource, _, request, response, _]) do
    record =
      %{"sequence" => sequence, "status" => status, "resource" => resource, "ended_at" => at}

    for {name, json} <- [{"request", request}, {"response", response}],
        json,
        into: record,
        do: {name, Jason.decode!(json)}
  end

  defp render("stream", at, [sequence | values]) do
    values |> List.last() |> Jason.decode!() |> Map.merge(%{"sequence" => sequence, "at" => at})
  end

  defp render("gap", at, [first, last, count | _]),
    do: %{"first_sequence" => first, "last_sequence" => last, "count" => count, "ended_at" => at}

  defp render("start", at, values), do: %{"start" => Enum.at(values, 5), "started_at" => at}

  defp encode(nil), do: nil
  defp encode(body), do: Jason.encode!(body)

  defp now, do: System.system_time(:millisecond)
end
