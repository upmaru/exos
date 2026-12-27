defmodule ExOS.Provider.Outcomes do
  @moduledoc """
  The outcomes of routed requests, kept on disk until ExOS has them.

  An outcome names the journal sequence of its admission, the HTTP status (`nil` if
  there was no answer) and the resource it made, if any. It has no other field, so a
  request's contents cannot end up here.

  At most `:limit` outcomes are kept. The ones after that are counted in a gap
  record, which ExOS journals in their place.
  """
  use GenServer
  alias ExOS.Provider.{Database, Observer}

  # AUTOINCREMENT never reuses an ID, so a late acknowledgement removes nothing new.
  @schema """
  CREATE TABLE outcomes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    type TEXT NOT NULL,
    sequence INTEGER NOT NULL,
    last_sequence INTEGER NOT NULL,
    count INTEGER NOT NULL,
    status INTEGER,
    resource TEXT,
    ended_at INTEGER NOT NULL
  ) STRICT
  """
  @batch 100

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc "Keeps an outcome. It is on disk when this returns."
  @spec report(GenServer.server(), pos_integer(), 100..599 | nil, String.t() | nil) :: :ok
  def report(server, sequence, status, resource \\ nil)
      when is_integer(sequence) and sequence > 0 and (is_nil(status) or status in 100..599) and
             (is_nil(resource) or (is_binary(resource) and byte_size(resource) <= 256)) do
    GenServer.call(server, {:report, sequence, status, resource})
  end

  @doc "The oldest outcomes that ExOS has not acknowledged."
  @spec pending(GenServer.server()) :: [map()]
  def pending(server), do: GenServer.call(server, :pending)

  @doc "Forgets every outcome up to `id`."
  @spec acknowledge(GenServer.server(), integer()) :: :ok
  def acknowledge(server, id), do: GenServer.call(server, {:acknowledge, id})

  @impl true
  def init(opts) do
    db = Database.open!(Path.join(opts[:directory], "outcomes.sqlite3"), @schema)
    # Any of these may have been sent before the restart.
    [[sent]] = Database.query!(db, "SELECT coalesce(max(id), 0) FROM outcomes")
    limit = Keyword.get(opts, :limit, 10_000)
    {:ok, %{db: db, limit: limit, sent: sent, observers: opts[:observers]}}
  end

  @impl true
  def handle_call({:report, sequence, status, resource}, _, state) do
    [[kept]] = Database.query!(state.db, "SELECT count(*) FROM outcomes WHERE type = 'outcome'")

    if kept < state.limit,
      do: insert(state.db, "outcome", sequence, sequence, 1, status, resource),
      else: extend_gap(state, sequence)

    Observer.publish(state.observers, :outcomes)
    {:reply, :ok, state}
  end

  def handle_call(:pending, _, state) do
    rows =
      Database.query!(
        state.db,
        "SELECT id, type, sequence, last_sequence, count, status, resource, ended_at FROM outcomes ORDER BY id LIMIT #{@batch}"
      )

    sent = Enum.reduce(rows, state.sent, fn [id | _], sent -> max(id, sent) end)
    {:reply, Enum.map(rows, &render/1), %{state | sent: sent}}
  end

  def handle_call({:acknowledge, id}, _, state) do
    Database.query!(state.db, "DELETE FROM outcomes WHERE id <= ?1", [id])
    {:reply, :ok, state}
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
        insert(state.db, "gap", sequence, sequence, 1, nil, nil)
    end
  end

  defp insert(db, type, first, last, count, status, resource) do
    Database.query!(
      db,
      """
      INSERT INTO outcomes (type, sequence, last_sequence, count, status, resource, ended_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
      """,
      [type, first, last, count, status, resource, System.system_time(:millisecond)]
    )
  end

  defp render([id, "outcome", sequence, _, _, status, resource, ended_at]) do
    %{
      "type" => "outcome",
      "id" => id,
      "sequence" => sequence,
      "status" => status,
      "resource" => resource,
      "ended_at" => ended_at
    }
  end

  defp render([id, "gap", first, last, count, _, _, ended_at]) do
    %{
      "type" => "gap",
      "id" => id,
      "first_sequence" => first,
      "last_sequence" => last,
      "count" => count,
      "ended_at" => ended_at
    }
  end
end
