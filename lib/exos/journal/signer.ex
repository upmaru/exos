defmodule ExOS.Journal.Signer do
  @moduledoc """
  Sign every five minutes and on demand. The provisioned host key is
  separate from gateway assertion keys. No ephemeral replacement is generated.
  """
  use GenServer
  require Logger

  alias ExOS.Gateway.Keys
  alias ExOS.Journal.Checkpoint
  alias Teals.MLDSA65

  @interval :timer.minutes(5)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def issue(host) do
    GenServer.call(__MODULE__, {:issue, host}, 6_000)
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  @impl true
  def init(opts) do
    case opts[:file] do
      nil ->
        :ignore

      path ->
        with {:ok, der} <- File.read(path), {:ok, key} <- MLDSA65.load_key(der) do
          schedule()
          {:ok, key}
        else
          _ -> {:stop, :invalid_checkpoint_key}
        end
    end
  end

  @impl true
  def handle_call({:issue, host}, _from, key) do
    {:reply, sign(key, host), key}
  end

  @impl true
  def handle_info(:tick, key) do
    case sign(key, :periodic) do
      {:ok, _} -> :ok
      _ -> Logger.warning("Journal checkpoint unavailable")
    end

    schedule()
    {:noreply, key}
  end

  defp sign(key, target) do
    with {:ok, seed} <- Keys.current(),
         true <- target in [:periodic, seed.host_id],
         {:ok, proof} <- Checkpoint.issue(seed.host_id, key) do
      {:ok, proof}
    else
      _ -> {:error, :journal_unavailable}
    end
  end

  defp schedule, do: Process.send_after(self(), :tick, @interval)
end
