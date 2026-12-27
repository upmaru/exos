defmodule ExOS.Providers do
  @moduledoc """
  The external providers of this host, and which of their operations can be used now.

  Every few seconds this process reads the enabled set and asks each provider for its
  live manifest. A provider's operations become active together, once its entry, its
  packaged files and the running provider agree. They are withdrawn together as soon as
  a check fails, the provider does not answer, or its entry changes or disappears. A
  provider that starts late or comes back is found by a later check.

    * Checks run outside this process, so a slow provider delays nobody. The result of a
      check counts only for the entry that it was started for, and only if the file still
      says the same. So a late result cannot activate a provider that was disabled.
    * Two enabled providers that offer the same operation for the same target, or two
      cassettes with the same name and other content, are both unavailable. ExOS does not
      choose between them. So no provider becomes active before the packaged files of all
      enabled providers were read.
    * Nothing is stored. After a restart nothing is active until it was verified again.

  An active operation is not a permission. The caller's scopes and the policy decide.
  Nothing dispatches to a provider yet, so none of these operations is in the catalog.
  """
  use GenServer
  require Logger

  alias ExOS.Providers.{Binding, Bundle, Client, Contract, EnabledSet}

  @interval :timer.seconds(5)
  @timeout :timer.seconds(3)
  @package_timeout :timer.seconds(30)

  @typedoc "Why a provider is not active."
  @type reason ::
          :starting
          | :no_operations
          | :invalid_entry
          | :conflict
          | :check_failed
          | :binding_mismatch
          | Bundle.failure()
          | :not_sent
          | :no_answer
          | :invalid_answer
          | {:refused, String.t()}

  @doc """
  Starts the checks. `:directory` holds the enabled set. Without it there are no
  providers. `:interval` and `:timeout` are in milliseconds.
  """
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The active operation with this ID on a target, and the provider that has it."
  @spec resolve(GenServer.server(), String.t(), String.t()) ::
          {:ok, Binding.t(), Contract.t()} | {:error, :unavailable}
  def resolve(server \\ __MODULE__, target, operation_id),
    do: GenServer.call(server, {:resolve, target, operation_id})

  @doc "The active bindings of a target."
  @spec bindings(GenServer.server(), String.t()) :: [Binding.t()]
  def bindings(server \\ __MODULE__, target), do: GenServer.call(server, {:bindings, target})

  @doc "Every provider in the enabled set, with the reason if it is not active."
  @spec status(GenServer.server()) :: %{String.t() => :active | {:inactive, reason()}}
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    {:ok, tasks} = Task.Supervisor.start_link()

    state = %{
      directory: opts[:directory],
      interval: Keyword.get(opts, :interval, @interval),
      timeout: Keyword.get(opts, :timeout, @timeout),
      tasks: tasks,
      unreadable: nil,
      providers: %{}
    }

    {:ok, state, {:continue, :check}}
  end

  @impl true
  def handle_continue(:check, %{directory: nil} = state), do: {:noreply, state}

  def handle_continue(:check, state) do
    Process.send_after(self(), :check, state.interval)
    {:noreply, state |> reconcile() |> start_checks()}
  end

  @impl true
  def handle_info(:check, state), do: {:noreply, state, {:continue, :check}}

  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, state),
    do: {:noreply, finish(state, ref, {:error, :check_failed})}

  @impl true
  def handle_call({:resolve, target, operation_id}, _from, state) do
    found =
      Enum.find_value(active(state), {:error, :unavailable}, fn
        %{target: ^target, contracts: %{^operation_id => contract}} = binding ->
          {:ok, binding, contract}

        _ ->
          nil
      end)

    {:reply, found, state}
  end

  def handle_call({:bindings, target}, _from, state),
    do: {:reply, Enum.filter(active(state), &(&1.target == target)), state}

  def handle_call(:status, _from, state),
    do: {:reply, Map.new(state.providers, fn {id, one} -> {id, summary(one)} end), state}

  defp active(state), do: for({_, %{status: {:active, binding}}} <- state.providers, do: binding)

  defp summary(%{status: {:active, _}}), do: :active
  defp summary(%{status: status}), do: status

  # The enabled set

  defp reconcile(state) do
    case EnabledSet.load(state.directory) do
      {:ok, entries} ->
        for {id, one} <- state.providers, not is_map_key(entries, id) do
          stop_check(state, one)
          Logger.info("Provider #{id} is not enabled any more.")
        end

        providers =
          Map.new(entries, fn {id, entry} -> {id, keep(state, id, state.providers[id], entry)} end)

        %{state | providers: providers, unreadable: nil}

      {:error, reason} ->
        # Without the set nobody can say what is enabled.
        if state.unreadable != reason,
          do: Logger.error("The enabled providers cannot be read: #{inspect(reason)}")

        for {_, one} <- state.providers, do: stop_check(state, one)
        %{state | providers: %{}, unreadable: reason}
    end
  end

  # An unchanged entry keeps what is known about it. Any other starts again from nothing.
  defp keep(_, _, %{entry: entry} = one, entry), do: one

  defp keep(state, id, previous, entry) do
    if previous, do: stop_check(state, previous)

    status =
      case entry do
        {:ok, %{manifest: nil}} -> {:inactive, :no_operations}
        {:ok, _} -> {:inactive, :starting}
        {:error, reason} -> {:inactive, reason}
      end

    if match?({:error, _}, entry), do: Logger.error("Provider #{id} has an invalid entry.")
    # Without a package there is nothing to read.
    read? = not match?({:ok, %{manifest: path}} when path != nil, entry)
    %{entry: entry, bundle: nil, read?: read?, check: nil, status: status}
  end

  defp stop_check(_, %{check: nil}), do: :ok

  defp stop_check(state, %{check: task}) do
    Process.demonitor(task.ref, [:flush])
    _ = Task.Supervisor.terminate_child(state.tasks, task.pid)
    :ok
  end

  # Checks
  #
  # First the packaged files of a provider are read, once for each entry: they are in the
  # Nix store, where nothing changes them. Every later check asks the running provider.

  defp start_checks(state) do
    providers =
      for {id, %{bundle: nil} = one} <- state.providers, into: state.providers do
        {id, start_check(state, one, &load/1)}
      end

    ask(%{state | providers: providers})
  end

  # Which providers are in conflict is known only when all packages were read. Until then
  # no provider becomes active. One that is active is still checked.
  defp ask(state) do
    conflicts = conflicts(state.providers)
    all_read? = all_read?(state.providers)
    timeout = state.timeout

    providers =
      for {id, %{bundle: %{} = bundle} = one} <- state.providers,
          id not in conflicts and (all_read? or summary(one) == :active),
          into: state.providers do
        {id, start_check(state, one, &live(&1, bundle, timeout))}
      end

    %{state | providers: providers}
  end

  defp all_read?(providers), do: Enum.all?(providers, fn {_, one} -> one.read? end)

  defp start_check(state, %{check: nil, entry: {:ok, %{manifest: path} = entry}} = one, fun)
       when path != nil,
       do: %{one | check: Task.Supervisor.async_nolink(state.tasks, fn -> fun.(entry) end)}

  defp start_check(_, one, _), do: one

  # Every other provider waits for this, so it must end.
  defp load(entry) do
    {:ok, _} = :timer.kill_after(@package_timeout)
    Bundle.load(entry)
  end

  defp live(entry, bundle, timeout) do
    expected =
      Map.merge(bundle.manifest, %{"target" => entry.target, "generation" => entry.generation})

    with {:ok, manifest} <- Client.manifest(entry.socket, timeout),
         {guard, ^expected} when is_binary(guard) and guard != "" <- Map.pop(manifest, "guard") do
      {:ok, guard}
    else
      # An error message of a provider can say anything, so only its kind is kept.
      {:error, {:refused, %{"kind" => kind}}} -> {:error, {:refused, kind}}
      {:error, _} = error -> error
      _ -> {:error, :binding_mismatch}
    end
  end

  # A result whose check is no longer the current one is dropped here.
  defp finish(state, ref, result) do
    case Enum.find(state.providers, fn {_, one} -> match?(%{check: %{ref: ^ref}}, one) end) do
      {id, %{bundle: nil} = one} -> packaged(state, id, %{one | check: nil, read?: true}, result)
      {id, one} -> answered(state, id, %{one | check: nil}, result)
      nil -> state
    end
  end

  defp packaged(state, id, one, {:ok, bundle}),
    do: state |> settle(id, %{one | bundle: bundle}, one.status) |> ask()

  defp packaged(state, id, one, {:error, reason}),
    do: state |> settle(id, one, {:inactive, reason}) |> ask()

  defp answered(state, id, one, result) do
    status = status(one, confirm(state, id, one, result))

    # A provider may have been enabled while this one was asked.
    if match?({:active, _}, status) and summary(one) != :active and
         not all_read?(state.providers),
       do: settle(state, id, one, {:inactive, :starting}),
       else: settle(state, id, one, status)
  end

  # The entry can have changed since the check started.
  defp confirm(state, id, one, {:ok, guard}) do
    if EnabledSet.entry(state.directory, id) == one.entry,
      do: {:ok, guard},
      else: {:error, :starting}
  end

  defp confirm(_, _, _, error), do: error

  defp settle(state, id, one, status) do
    providers = Map.put(state.providers, id, one)
    conflicts = conflicts(providers)

    providers =
      Map.new(providers, fn {other, one} ->
        status =
          cond do
            other in conflicts -> {:inactive, :conflict}
            other == id -> status
            true -> one.status
          end

        {other, report(other, one, status)}
      end)

    %{state | providers: providers}
  end

  defp status(one, {:ok, guard}) do
    {:ok, entry} = one.entry

    {:active,
     %Binding{
       provider: entry.provider,
       version: entry.version,
       target: entry.target,
       generation: entry.generation,
       socket: entry.socket,
       cassette: one.bundle.cassette,
       guard: guard,
       contracts: one.bundle.contracts
     }}
  end

  defp status(_, {:error, reason}), do: {:inactive, reason}

  defp report(id, one, status) do
    updated = %{one | status: status}

    case {summary(one), summary(updated)} do
      {same, same} ->
        :ok

      {_, :active} ->
        Logger.info("Provider #{id} is active.")

      {_, {:inactive, reason}} ->
        Logger.warning("Provider #{id} is unavailable: #{inspect(reason, printable_limit: 64)}")
    end

    updated
  end

  # What two enabled providers may not share. It follows from their packaged files, so it
  # does not depend on which of them runs, or started first.
  defp conflicts(providers) do
    known =
      for {id, %{bundle: %{} = bundle, entry: {:ok, entry}}} <- providers, do: {id, entry, bundle}

    for {id, entry, bundle} <- known,
        {other, other_entry, other_bundle} <- known,
        id != other,
        same_operation?(entry, bundle, other_entry, other_bundle) or
          (bundle.cassette.name == other_bundle.cassette.name and
             bundle.cassette.digest != other_bundle.cassette.digest),
        uniq: true,
        do: id
  end

  defp same_operation?(entry, bundle, other_entry, other) do
    entry.target == other_entry.target and
      not MapSet.disjoint?(
        MapSet.new(Map.keys(bundle.contracts)),
        MapSet.new(Map.keys(other.contracts))
      )
  end
end
