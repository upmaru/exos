defmodule ExOS.Gateway.Keys do
  @moduledoc """
  Holds the seed that admission verifies against.

  The seed is loaded once at start from the configured file. A missing or invalid
  seed leaves the host without keys: the service still runs, so operator recovery
  works, and admission answers `keys_unavailable`. `reload/0` re-reads the file, so
  removing a key ID from the seed revokes it without restarting the release.

  Whoever called `subscribe/0` gets `:seed_changed` after each reload, whether or not the
  seed is another one.
  """

  use GenServer
  require Logger

  alias ExOS.Gateway.Seed
  alias ExOS.Journal

  @topic "gateway:keys"

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, Keyword.get(opts, :seed_file), name: __MODULE__)
  end

  @doc "Returns the loaded seed, or the reason there is none."
  @spec current() :: {:ok, Seed.t()} | {:error, atom()}
  def current do
    GenServer.call(__MODULE__, :current)
  catch
    :exit, _ -> {:error, :keys_unavailable}
  end

  @doc """
  Reloads the seed from the configured file and journals a changed reader key.
  If the journal is unavailable, the change is journaled before the next sealed
  content or at the next start.
  """
  @spec reload() :: {:ok, Seed.t()} | {:error, atom()}
  def reload do
    result = GenServer.call(__MODULE__, :reload)
    changed()

    # From the caller, because the journal writer reads the current seed.
    with {:error, _} <- Journal.sync_reader_key(),
         do: Logger.warning("The reader key change is not journaled yet")

    result
  end

  @doc "Replaces the seed in memory. Used by tests and by trusted provisioning code."
  @spec put(Seed.t() | {:error, atom()}) :: :ok
  def put(%Seed{} = seed), do: replace({:ok, seed})
  def put({:error, reason}), do: replace({:error, reason})

  defp replace(result) do
    :ok = GenServer.call(__MODULE__, {:put, result})
    changed()
  end

  @doc "Sends the caller `:seed_changed` after each reload."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(ExOS.PubSub, @topic)

  defp changed, do: Phoenix.PubSub.local_broadcast(ExOS.PubSub, @topic, :seed_changed)

  @impl true
  def init(seed_file), do: {:ok, {seed_file, load(seed_file)}}

  @impl true
  def handle_call(:current, _from, {_, result} = state), do: {:reply, result, state}

  def handle_call(:reload, _from, {seed_file, _}) do
    result = load(seed_file)
    {:reply, result, {seed_file, result}}
  end

  def handle_call({:put, result}, _from, {seed_file, _}), do: {:reply, :ok, {seed_file, result}}

  defp load(seed_file) do
    case Seed.load(seed_file) do
      {:ok, seed} ->
        Logger.info(
          "Loaded the appliance seed for host #{seed.host_id} with #{map_size(seed.keys)} gateway keys"
        )

        {:ok, seed}

      {:error, reason} = error ->
        Logger.warning("No usable appliance seed (#{reason}); admission refuses every request")
        error
    end
  end
end
