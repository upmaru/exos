defmodule ExOS.Journal.Signer do
  @moduledoc """
  Sign every five minutes and on demand. The provisioned host key is
  separate from gateway assertion keys. No ephemeral replacement is generated.
  """
  use GenServer
  require Logger

  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Checkpoint, Cut}
  alias Teals.MLDSA65

  @interval :timer.minutes(5)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def issue(host) do
    GenServer.call(__MODULE__, {:issue, host}, 6_000)
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  @doc "Signs a manifest for a cut at or before `through` (`ExOS.Journal.Cut.propose/3`)."
  def propose(host, through) do
    GenServer.call(__MODULE__, {:propose, host, through}, 60_000)
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  @doc "The public half of the host key."
  def public_key do
    GenServer.call(__MODULE__, :public_key)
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
          {:ok, {key, nil}}
        else
          _ -> {:stop, :invalid_checkpoint_key}
        end
    end
  end

  @impl true
  def handle_call({:issue, host}, _from, state) do
    {reply, next} = sign(state, host)
    {:reply, reply, next}
  end

  def handle_call(:public_key, _from, {key, _} = state),
    do: {:reply, MLDSA65.public_key(key), state}

  def handle_call({:propose, host, through}, _from, {key, _} = state) do
    reply =
      case Keys.current() do
        {:ok, %{host_id: ^host}} -> Cut.propose(host, key, through)
        _ -> {:error, :journal_unavailable}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    {result, next} = sign(state, :periodic)
    if match?({:error, _}, result), do: Logger.warning("Journal checkpoint unavailable")
    schedule()
    {:noreply, next}
  end

  defp sign({key, previous} = state, target) do
    with {:ok, seed} <- Keys.current(),
         true <- target in [:periodic, seed.host_id],
         {:ok, proof} <- Checkpoint.issue(seed.host_id, key, previous) do
      {{:ok, proof}, {key, proof}}
    else
      _ -> {{:error, :journal_unavailable}, state}
    end
  end

  defp schedule, do: Process.send_after(self(), :tick, @interval)
end
