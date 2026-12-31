defmodule ExOS.Journal.Writer do
  @moduledoc """
  Serializes journal writes through one process, because SQLite allows one writer and
  each entry's hash depends on the previous one.

  Every failure, including this process being down, is reported as
  `:journal_unavailable` so callers fail closed. The log says which kind it was, without
  any content.

  The writer checks the local caller is alive before starting work and again
  before returning from the transaction callback. Each job also carries two
  monotonic deadlines derived from its call timeout:

    * the start deadline, `start_within` after the call (default 4 s). A job still
      queued at that point, for example behind a slow write, is skipped and answered
      with `:journal_unavailable`;
    * the commit deadline, halfway between the start deadline and the call timeout
      (default 5 s). A job that started in time but is still running then is rolled
      back instead of committed.

  A timeout can cancel a pending job. Once the writer has claimed permission
  to commit, the caller waits for the database result even past the timeout.
  """

  use GenServer
  require Logger

  alias ExOS.Repo

  @start_within 4_000
  @timeout 5_000

  @pending 0
  @committing 1
  @cancelled 2

  @doc false
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))

  @typep result :: {:ok, term()} | {:error, term()}
  @typep checkpoint :: (-> :ok | {:error, :journal_unavailable})

  @doc """
  Runs `fun` in a write transaction in the writer process. `fun` returns `{:ok, value}`
  to commit or `{:error, reason}` to roll back. Exceptions, exits, a missed start
  deadline and a missed commit deadline become `{:error, :journal_unavailable}`.

  For long jobs a one-argument callback receives a function to call between
  steps. It returns `:ok` or `{:error, :journal_unavailable}` when the caller
  has gone or the commit deadline has passed. The final check always runs
  before committing, even if the callback uses no checkpoints.

  Options: `:server` (default `#{inspect(__MODULE__)}`), `:start_within` and `:timeout`
  in milliseconds (defaults #{@start_within} and #{@timeout}). `:timeout` must be
  greater than `:start_within`. It bounds the wait for a commit decision,
  not the duration of SQLite's COMMIT.
  """
  @spec run((-> result()) | (checkpoint() -> result()), keyword()) :: result()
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

    decision = :atomics.new(1, [])
    request = :gen_server.send_request(server, {:run, fun, start_by, commit_by, decision})

    case :gen_server.wait_response(request, timeout) do
      :timeout -> cancel_or_wait(request, decision)
      response -> outcome(response)
    end
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  # Only one side can move the job out of pending. wait_response keeps the
  # request alias alive on timeout so we can still receive a slow COMMIT.
  defp cancel_or_wait(request, decision) do
    case :atomics.compare_exchange(decision, 1, @pending, @cancelled) do
      :ok ->
        _ = :gen_server.receive_response(request, 0)
        refuse("the writer did not answer in time")

      @committing ->
        outcome(:gen_server.receive_response(request, :infinity))
    end
  end

  defp outcome({:reply, result}), do: result
  defp outcome({:error, _}), do: refuse("the writer is not running")

  defp refuse(reason) do
    Logger.error("Journal write refused: #{reason}")
    {:error, :journal_unavailable}
  end

  @impl true
  def init(:ok), do: {:ok, nil}

  @impl true
  def handle_call({:run, fun, start_by, commit_by, decision}, {caller, _}, state) do
    cond do
      waiting?(caller, start_by) ->
        {:reply, transact(fun, caller, commit_by, decision), state}

      alive?(caller) and :atomics.get(decision, 1) == @pending ->
        {:reply, refuse("the writer was busy until its start deadline"), state}

      # Nobody waits for the answer: the caller ended, or gave up and has logged that.
      true ->
        {:reply, {:error, :journal_unavailable}, state}
    end
  end

  defp transact(fun, caller, commit_by, decision) do
    Repo.transaction(
      fn ->
        case perform(fun, caller, commit_by) do
          {:ok, value} -> commit_if_waiting(value, caller, commit_by, decision)
          {:error, reason} -> Repo.rollback(reason)
        end
      end,
      timeout: :infinity
    )
  rescue
    exception ->
      # Log the exception type only: messages can quote statement parameters.
      Logger.error("Journal write failed with #{inspect(exception.__struct__)}")
      {:error, :journal_unavailable}
  catch
    # The pool exits a process that waits for a connection if the pool ends meanwhile. This
    # process stays, because it would take all jobs behind this one with it.
    :exit, reason ->
      Logger.error("Journal write failed with an exit#{origin(reason)}")
      {:error, :journal_unavailable}
  end

  defp perform(fun, _, _) when is_function(fun, 0), do: fun.()

  defp perform(fun, caller, commit_by) do
    fun.(fn ->
      if waiting?(caller, commit_by),
        do: :ok,
        else: refuse("the caller ended or the commit deadline passed")
    end)
  end

  # The arguments of the call can hold content.
  defp origin({_, {module, function, arguments}})
       when is_atom(module) and is_atom(function) and is_list(arguments),
       do: " in #{inspect(module)}.#{function}"

  defp origin(_), do: ""

  defp waiting?(caller, deadline),
    do: System.monotonic_time(:millisecond) < deadline and alive?(caller)

  defp alive?(caller), do: node(caller) == node() and Process.alive?(caller)

  defp commit_if_waiting(value, caller, commit_by, decision) do
    if waiting?(caller, commit_by) and
         :atomics.compare_exchange(decision, 1, @pending, @committing) == :ok do
      value
    else
      Logger.error("Journal write rolled back after caller exit or commit deadline")
      Repo.rollback(:journal_unavailable)
    end
  end
end
