defmodule ExOS.Journal.Writer do
  @moduledoc """
  Serializes journal writes through one process, because SQLite allows one writer and
  each entry's hash depends on the previous one.

  Every failure, including this process being down, is reported as
  `:journal_unavailable` so callers fail closed.
  """

  use GenServer
  require Logger

  alias ExOS.Repo

  @timeout 5_000

  @doc false
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Runs `fun` in a write transaction in the writer process. `fun` returns `{:ok, value}`
  to commit or `{:error, reason}` to roll back. Exceptions and exits become
  `{:error, :journal_unavailable}`.
  """
  @spec run((-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def run(fun, server \\ __MODULE__) do
    GenServer.call(server, {:run, fun}, @timeout)
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  @impl true
  def init(:ok), do: {:ok, nil}

  @impl true
  def handle_call({:run, fun}, _from, state) do
    {:reply, transact(fun), state}
  end

  defp transact(fun) do
    Repo.transaction(fn ->
      case fun.() do
        {:ok, value} -> value
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  rescue
    exception ->
      # Log the exception type only: messages can quote statement parameters.
      Logger.error("Journal write failed with #{inspect(exception.__struct__)}")
      {:error, :journal_unavailable}
  end
end
