defmodule ExOS.Journal.Collector do
  @moduledoc """
  Brings the output of a running execution into the journal without losing any of it.

  Reserve before the intent commits, then start:

      {:ok, attempt} = Collector.reserve(execution, "provider", operation_id, 8_388_608)
      # commit the intent and start the operation
      :ok = Collector.start(attempt)

  One process per attempt reads a chunk from its `ExOS.Journal.Producer`, seals it,
  stores it in `ExOS.Journal.Spool` and only then releases it. If it cannot be sealed or
  stored, nothing is released, so the producer waits. Records move from the spool to the
  journal in order, each with its import key (execution, step, attempt and ordinal) in
  one transaction, and leave the spool after that commit. While SQLite cannot be written
  they stay in the spool.

  The process holds no state of its own. After a crash the spool and the journal say
  where to continue, and the producer never has to run the operation again. A chunk that
  is missing, unreadable or different from the one already imported becomes an
  `output_gap` entry, and an execution with a gap ends as indeterminate.
  """

  import Ecto.Query
  require Logger

  alias ExOS.Capability.Audit
  alias ExOS.Executions.Execution
  alias ExOS.{Journal, Repo, UUIDv7}
  alias ExOS.Journal.{Content, Entry, Projection, Retention, Spool, Writer}

  @codes ~w(ok failed not_found unavailable limit_exceeded incomplete transfer_limit indeterminate)

  @doc """
  Reserves durable space for up to `bytes` of output of a recorded execution. Refuses
  if the host has not registered `producer`, because its output could not be resumed.
  """
  @spec reserve(Execution.t() | map(), String.t(), String.t(), pos_integer()) ::
          {:ok, Spool.attempt()}
          | {:error, :unrecoverable_producer | :storage_low | :spool_unavailable}
  def reserve(%{id: execution_id, step_id: step_id}, producer, source, bytes) do
    attempt = %Spool{
      id: UUIDv7.generate(),
      execution_id: execution_id,
      step_id: step_id,
      producer: producer,
      source: source,
      chunks: div(bytes + Spool.chunk_bytes() - 1, Spool.chunk_bytes())
    }

    with {:ok, _} <- producer(attempt),
         :ok <- Retention.ready(),
         :ok <- Spool.reserve(attempt),
         do: {:ok, attempt}
  end

  @doc "Collects in the background. Call it once the intent has committed."
  @spec start(Spool.attempt()) :: :ok | {:error, term()}
  def start(attempt) do
    with {:ok, _} <-
           Task.Supervisor.start_child(__MODULE__, fn -> run(attempt) end, restart: :transient),
         do: :ok
  end

  @doc "Returns the reservation of an attempt that will not start."
  @spec cancel(Spool.attempt()) :: :ok | {:error, term()}
  defdelegate cancel(attempt), to: Spool, as: :remove

  @doc """
  Startup only. Imports everything the spool already holds, before any new work, and
  returns the attempts to continue with `start/1`. It never calls a producer. Without a
  writable journal it fails, and every record that is not imported stays in the spool.
  """
  @spec recover() :: {:ok, [Spool.attempt()]} | {:error, :journal_unavailable}
  def recover do
    with :ok <- Spool.prepare(),
         {:ok, attempts, unreadable} <- Spool.attempts(),
         :ok <- each(unreadable, &unreadable/1),
         :ok <- each(attempts, &drain/1) do
      {:ok, attempts}
    else
      _ -> {:error, :journal_unavailable}
    end
  rescue
    exception ->
      Logger.error("Output recovery failed with #{inspect(exception.__struct__)}")
      {:error, :journal_unavailable}
  end

  defp each(list, fun) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp drain(attempt) do
    case attempt |> resume() |> import_ready() do
      {:error, _} -> {:error, :journal_unavailable}
      _ -> :ok
    end
  end

  defp unreadable(name) do
    metadata = %{"attempt_id" => name, "reason" => "unreadable_attempt"}

    with {:ok, _} <- Writer.run(fn -> append_gap(metadata) end),
         do: Spool.set_aside(name)
  end

  @doc false
  def run(attempt) do
    with :retry <- collect(attempt) do
      pause()
      run(attempt)
    end
  end

  defp collect(attempt) do
    attempt |> resume() |> loop()
  rescue
    exception ->
      Logger.error("Output collection failed with #{inspect(exception.__struct__)}")
      :retry
  catch
    :exit, _ -> :retry
  end

  # `import` is the next ordinal for the journal and `persist` the next one for the
  # spool. Everything below `persist` is durable or lost, so the producer may discard
  # it. `last` is the last ordinal with a record. `lost` says why an ordinal has none.
  # `ended` means that the producer has nothing more to say.
  defp resume(attempt) do
    done = imported(attempt)
    stored = Spool.ordinals(attempt)

    %{
      attempt: attempt,
      started: match?(%{current_state: "running"}, Repo.get(Execution, attempt.execution_id)),
      imported: done,
      import: Enum.min([done + 1 | stored]),
      persist: done + 1,
      released: 0,
      last: Enum.max([done | stored]),
      lost: %{},
      ended: false,
      damaged: false
    }
  end

  defp loop(state) do
    case import_ready(state) do
      {:done, state} ->
        close(state)

      {:open, state} ->
        state |> produce() |> loop()

      {:error, %{started: false}} ->
        :retry

      {:error, state} ->
        # Keep collecting into the reserved space while the journal is away.
        if state.ended, do: pause()
        state |> produce() |> loop()
    end
  end

  # The spool goes last, so a crash before this repeats the release.
  defp close(%{attempt: attempt} = state) do
    release(state, state.last)
    if state.damaged, do: Spool.set_aside(attempt.id), else: Spool.remove(attempt)
    :ok
  end

  ## Producer to spool

  defp produce(%{ended: true} = state), do: state

  defp produce(%{attempt: attempt} = state) do
    n = max(state.persist, state.import)
    state = release(%{state | persist: n}, n - 1)

    case Spool.fetch(attempt, n) do
      {:ok, %{"kind" => "end"}} -> release(%{state | ended: true, persist: n + 1}, n)
      :missing -> read(state)
      _ -> %{state | persist: n + 1}
    end
  end

  defp read(%{attempt: attempt, persist: n} = state) do
    case ask(attempt, n) do
      {:chunk, bytes} when byte_size(bytes) <= 65_536 and n <= attempt.chunks ->
        keep(state, output(bytes))

      {:chunk, _} ->
        lose(%{state | last: n}, "limit_exceeded")

      # Only a gap leads past the reserved files. It already decides the outcome, so do
      # not ask a full disk for one more.
      {:end, _} when n > attempt.chunks + 1 ->
        %{state | ended: true}

      {:end, code} ->
        code = if code in @codes, do: code, else: "failed"
        state = keep(state, {:ok, %{"kind" => "end", "code" => code}})
        %{state | ended: state.persist > n}

      {:error, :unavailable} ->
        pause()
        state

      {:error, reason} ->
        lose(state, to_string(reason))
    end
  end

  defp ask(attempt, n) do
    with {:ok, producer} <- producer(attempt), do: producer.read(attempt.source, n)
  end

  # Without the reader key or a writable spool nothing is released, so the producer
  # keeps its chunk and the next round asks for it again.
  defp keep(%{attempt: attempt, persist: n} = state, record) do
    with {:ok, fields} <- record,
         :ok <- Spool.put(attempt, n, fields) do
      release(%{state | persist: n + 1, last: max(state.last, n)}, n)
    else
      _ ->
        pause()
        state
    end
  end

  defp output(bytes) do
    with {:ok, content} <- Content.seal(bytes) do
      {:ok,
       %{"kind" => "output", "content" => Content.reference(content), "sealed" => content.sealed}}
    end
  end

  # What was stored after a lost chunk is still worth keeping.
  defp lose(%{persist: n} = state, reason) do
    lost = Map.put(state.lost, n, reason)
    %{state | lost: lost, persist: n + 1, ended: n >= state.last}
  end

  defp release(%{released: released} = state, n) when n <= released, do: state

  defp release(%{attempt: attempt} = state, n) do
    with {:ok, producer} <- producer(attempt), do: :ok = producer.release(attempt.source, n)
    %{state | released: n}
  end

  ## Spool to journal

  defp import_ready(%{started: false} = state), do: settle(state)

  defp import_ready(%{attempt: attempt, import: n, imported: done} = state) do
    final = state.ended and n + 1 >= state.persist

    case state do
      %{lost: %{^n => reason}} when final -> conclude(state, reason)
      %{lost: %{^n => reason}} -> gap(state, reason)
      %{ended: true, persist: persist} when n >= persist -> conclude(state, nil)
      _ -> import_next(state, Spool.fetch(attempt, n), n <= done)
    end
  end

  defp import_next(state, {:ok, record}, _), do: store(state, record)
  defp import_next(state, :corrupt, _), do: gap(%{state | damaged: true}, "corrupt")
  defp import_next(state, :missing, true), do: import_ready(%{state | import: state.import + 1})
  defp import_next(state, :missing, false), do: {:open, state}

  defp store(%{attempt: attempt, import: n} = state, record) do
    case Writer.run(fn -> import_record(attempt, n, record) end) do
      {:ok, :ended} ->
        {:done, state}

      {:ok, :stored} ->
        Spool.delete(attempt, n)
        import_ready(%{state | import: n + 1})

      {:error, :conflict} ->
        gap(%{state | damaged: true}, "conflict")

      _ ->
        {:error, state}
    end
  end

  defp gap(%{attempt: attempt, import: n} = state, reason) do
    case Writer.run(fn -> record_gap(attempt, n, reason) end) do
      {:ok, _} -> import_ready(%{state | import: n + 1})
      _ -> {:error, state}
    end
  end

  # Nothing says how the operation ended. The last gap and the outcome commit together.
  defp conclude(%{attempt: attempt, import: n} = state, reason) do
    case Writer.run(fn -> conclude(attempt, n, reason) end) do
      {:ok, _} -> {:done, state}
      _ -> {:error, state}
    end
  end

  # The execution is not running. Either it never started and there is nothing to keep,
  # or it ended and only the clean-up is missing. Any other record does not belong here.
  defp settle(%{attempt: attempt} = state) do
    Enum.reduce_while(Spool.ordinals(attempt), {:done, state}, &settle_record/2)
  end

  defp settle_record(n, {:done, %{attempt: attempt} = state}) do
    case Writer.run(fn -> settle(attempt, n, Spool.fetch(attempt, n)) end) do
      {:ok, :known} -> {:cont, {:done, state}}
      {:ok, _} -> {:cont, {:done, %{state | damaged: true}}}
      _ -> {:halt, {:error, state}}
    end
  end

  ## In the writer

  defp conclude(attempt, n, reason) do
    with {:ok, _} <- if(reason, do: record_gap(attempt, n, reason), else: {:ok, nil}),
         %Execution{current_state: "running"} = execution <-
           Projection.checked(Execution, attempt.execution_id) do
      outcome(attempt, execution, "indeterminate", key(attempt))
    else
      {:error, _} = error -> error
      _ -> {:ok, :ended}
    end
  end

  defp import_record(attempt, n, record) do
    with {:ok, :new} <- known(attempt, n, record),
         %Execution{current_state: "running"} = execution <-
           Projection.checked(Execution, attempt.execution_id) do
      append(attempt, execution, n, record)
    else
      {:ok, :known} -> {:ok, if(record["kind"] == "end", do: :ended, else: :stored)}
      _ -> {:error, :conflict}
    end
  end

  defp settle(attempt, n, {:ok, record}) do
    case known(attempt, n, record) do
      {:ok, :known} -> {:ok, :known}
      _ -> record_gap(attempt, n, "conflict")
    end
  end

  defp settle(attempt, n, _), do: record_gap(attempt, n, "corrupt")

  defp known(attempt, n, record) do
    case Repo.one(
           where(keyed(attempt), [e], fragment("json_extract(?, '$.ordinal')", e.metadata) == ^n)
         ) do
      nil -> {:ok, :new}
      entry -> same(Journal.metadata(entry), record)
    end
  end

  defp same(%{"record_sha256" => digest}, %{"sha256" => digest}), do: {:ok, :known}
  defp same(_, _), do: {:error, :conflict}

  defp append(attempt, execution, n, %{"kind" => "output"} = record) do
    %{"id" => id, "length" => length, "key_id" => key_id} = record["content"]
    content = %Content{id: id, sealed: record["sealed"], length: length, key_id: key_id}

    attrs =
      execution
      |> Map.take([:gateway, :principal, :target])
      |> Map.merge(%{
        kind: "execution_output",
        metadata: key(attempt, n, record),
        content: content
      })
      |> Journal.Namespace.put(execution.namespace)

    with {:ok, _} <- Journal.append_spooled(attrs, now()), do: {:ok, :stored}
  end

  defp append(attempt, execution, n, %{"kind" => "end", "code" => code} = record) do
    with {:ok, _} <- outcome(attempt, execution, code, key(attempt, n, record)),
         do: {:ok, :ended}
  end

  defp outcome(attempt, execution, code, metadata) do
    # Output that is not complete never counts as success.
    recovery =
      if Repo.exists?(gaps(attempt)),
        do: %{"code" => "indeterminate", "recovery" => "output_gap"},
        else: %{"code" => code}

    metadata =
      metadata
      |> Map.merge(%{
        "operation_id" => execution.operation_id,
        "contract_version" => execution.contract_version,
        "correlation_id" => execution.id,
        # A running receipt points at its intent.
        "intent_sequence" => execution.journal_sequence
      })
      |> Map.merge(governed_by(execution.journal_sequence))
      |> Map.merge(recovery)

    execution
    |> Map.take([:gateway, :principal, :target])
    |> Map.merge(%{kind: "capability_outcome", metadata: metadata})
    |> Audit.append_and_project(now())
  end

  # The outcome names the policy its intent was admitted under, if any.
  defp governed_by(intent),
    do: Repo.get!(Entry, intent) |> Journal.metadata() |> Map.take(["policy"])

  # At most one entry per gap, however often recovery repeats.
  defp record_gap(attempt, n, reason) do
    recorded =
      where(
        gaps(attempt),
        [e],
        fragment("json_extract(?, '$.missing_ordinal')", e.metadata) == ^n
      )

    if Repo.exists?(recorded),
      do: {:ok, :recorded},
      else:
        attempt
        |> key()
        |> Map.merge(%{"missing_ordinal" => n, "reason" => reason})
        |> append_gap()
  end

  defp append_gap(metadata) do
    Logger.error("Execution output has a gap (#{metadata["reason"]})")

    metadata
    |> Map.put("event", "output_gap")
    |> Journal.maintenance()
    |> Journal.append_in_transaction(now())
  end

  defp key(attempt) do
    %{
      "execution_id" => attempt.execution_id,
      "step_id" => attempt.step_id,
      "attempt_id" => attempt.id
    }
  end

  defp key(attempt, n, record),
    do: Map.merge(key(attempt), %{"ordinal" => n, "record_sha256" => record["sha256"]})

  # The terms of the unique index, so that SQLite uses it.
  defp keyed(attempt) do
    from e in Entry,
      where: fragment("json_extract(?, '$.ordinal') IS NOT NULL", e.metadata),
      where: fragment("json_extract(?, '$.execution_id')", e.metadata) == ^attempt.execution_id,
      where: fragment("json_extract(?, '$.step_id')", e.metadata) == ^attempt.step_id,
      where: fragment("json_extract(?, '$.attempt_id')", e.metadata) == ^attempt.id
  end

  defp gaps(attempt) do
    from e in Entry,
      where: e.kind == "journal",
      where: fragment("json_extract(?, '$.execution_id')", e.metadata) == ^attempt.execution_id,
      where: fragment("json_extract(?, '$.attempt_id')", e.metadata) == ^attempt.id,
      where: fragment("json_extract(?, '$.event')", e.metadata) == "output_gap"
  end

  # The last ordinal that is settled, by its import or by its gap.
  defp imported(attempt) do
    stored =
      Repo.one(
        from e in keyed(attempt),
          select: max(fragment("json_extract(?, '$.ordinal')", e.metadata))
      )

    missing =
      Repo.one(
        from e in gaps(attempt),
          select: max(fragment("json_extract(?, '$.missing_ordinal')", e.metadata))
      )

    max(stored || 0, missing || 0)
  end

  defp producer(%{producer: name}) do
    with %{^name => module} <- config()[:producers] || %{},
         true <- Code.ensure_loaded?(module) and function_exported?(module, :read, 2) do
      {:ok, module}
    else
      _ -> {:error, :unrecoverable_producer}
    end
  end

  defp config, do: Application.get_env(:exos, __MODULE__, [])
  defp pause, do: Process.sleep(config()[:retry_ms] || 1_000)
  defp now, do: System.os_time(:millisecond)
end
