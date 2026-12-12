defmodule ExOS.Journal.Writer do
  @moduledoc """
  Serializes journal writes through one process, because SQLite allows one writer and
  each entry's hash depends on the previous one.

  Every failure, including this process being down, is reported as
  `:journal_unavailable` so callers fail closed.

  The writer checks the local caller is alive before starting work and again
  before returning from the transaction callback. Each job also carries two
  monotonic deadlines derived from its call timeout:

    * the start deadline, `start_within` after the call (default 4 s). A job still
      queued at that point, for example behind a slow write, is skipped and answered
      with `:journal_unavailable`;
    * the commit deadline, halfway between the start deadline and the call timeout
      (default 5 s). A job that started in time but is still running then is rolled
      back instead of committed.

  The remaining time is headroom for SQLite to commit and for the reply.
  Once COMMIT begins, a timeout cannot cancel it.
  """

  use GenServer
  require Logger

  alias ExOS.Repo

  @start_within 4_000
  @timeout 5_000

  @doc false
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Runs `fun` in a write transaction in the writer process. `fun` returns `{:ok, value}`
  to commit or `{:error, reason}` to roll back. Exceptions, exits, a missed start
  deadline and a missed commit deadline become `{:error, :journal_unavailable}`.

  Options: `:server` (default `#{inspect(__MODULE__)}`), `:start_within` and `:timeout`
  in milliseconds (defaults #{@start_within} and #{@timeout}). `:timeout` must be
  greater than `:start_within`.
  """
  @spec run((-> {:ok, term()} | {:error, term()}), keyword()) ::
          {:ok, term()} | {:error, term()}
  def run(fun, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    start_within = Keyword.get(opts, :start_within, @start_within)
    timeout = Keyword.get(opts, :timeout, @timeout)

    unless is_integer(start_within) and is_integer(timeout) and 0 < start_within and
             start_within < timeout do
      raise ArgumentError, "the writer timeout must be greater than start_within"
    end

    now = System.monotonic_time(:millisecond)
    start_by = now + start_within
    commit_by = now + div(start_within + timeout, 2)

    GenServer.call(server, {:run, fun, start_by, commit_by}, timeout)
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  @impl true
  def init(:ok), do: {:ok, nil}

  @impl true
  def handle_call({:run, fun, start_by, commit_by}, {caller, _}, state) do
    if waiting?(caller, start_by) do
      {:reply, transact(fun, caller, commit_by), state}
    else
      {:reply, {:error, :journal_unavailable}, state}
    end
  end

  defp transact(fun, caller, commit_by) do
    Repo.transaction(fn ->
      case fun.() do
        {:ok, value} -> commit_if_waiting(value, caller, commit_by)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  rescue
    exception ->
      # Log the exception type only: messages can quote statement parameters.
      Logger.error("Journal write failed with #{inspect(exception.__struct__)}")
      {:error, :journal_unavailable}
  end

  defp waiting?(caller, deadline) do
    System.monotonic_time(:millisecond) < deadline and node(caller) == node() and
      Process.alive?(caller)
  end

  defp commit_if_waiting(value, caller, commit_by) do
    if waiting?(caller, commit_by) do
      value
    else
      Logger.error("Journal write rolled back after caller exit or commit deadline")
      Repo.rollback(:journal_unavailable)
    end
  end
end
