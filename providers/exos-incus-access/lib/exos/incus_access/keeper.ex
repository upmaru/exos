defmodule ExOS.IncusAccess.Keeper do
  @moduledoc """
  The one process that decides which list counts, writes the state directory and knows the
  status. It never waits for Incus: `ExOS.IncusAccess.Pass` does that in a process of its
  own, one at a time, and asks this one for each move in the record. So a list is accepted
  and the status is answered while Incus takes its time.

  A list that is accepted during a pass makes that pass stale. The next one starts as soon
  as it has ended.

  | Option | Value |
  | --- | --- |
  | `:directory`, `:runtime` | The state directory, and the one below `/run` |
  | `:owner` | The user that owns both |
  | `:socket`, `:url` | The Unix socket of Incus, and the address for the provider |
  | `:seed`, `:gateway` | The file of the seed, and the gateway in it that signs lists |
  | `:now` | The time in milliseconds, as a function |
  | `:every`, `:retry` | Milliseconds until the next pass, also after one that could not end |
  | `:answer` | Milliseconds after which a list is answered with the status so far |
  | `:done` | Called with the name of each operation on a file and each request, for tests |
  """
  use GenServer
  require Logger

  alias ExOS.IncusAccess.{
    AccessList,
    Authority,
    Files,
    Handover,
    Pair,
    Pass,
    Record,
    Start,
    State
  }

  @list "list"
  @defaults %{every: 50_000, retry: 5_000, answer: 20_000}

  # `seen` has the highest numbers. `base` is the generation that a list has to exceed if
  # nothing on a damaged disk says one.
  defstruct [:options, :start, :list, :text, :seen, :base, :certificate, :pass, :timer] ++
              [
                :corrected,
                :told,
                :detail,
                compared: nil,
                tries: 0,
                waiting: [],
                known: Pass.nobody()
              ] ++
              [reason: :incus_unavailable, projects: [], skipped: []]

  @doc "Starts it. `:name` is optional."
  def start_link(options) do
    {name, options} = Keyword.pop(options, :name)
    GenServer.start_link(__MODULE__, options, if(name, do: [name: name], else: []))
  end

  @doc "Hands over a list and waits until Incus has it, but not longer than `:answer`."
  @spec put(GenServer.server(), binary()) :: {:ok, map()} | {:error, atom()}
  def put(keeper, text), do: GenServer.call(keeper, {:list, text}, :infinity)

  @doc "The status as in design decision 10, for JSON."
  @spec status(GenServer.server()) :: map()
  def status(keeper), do: GenServer.call(keeper, :status, :infinity)

  @impl true
  def init(options) do
    # The process of a pass is linked, so that it never outlives this one.
    Process.flag(:trap_exit, true)
    options = Map.merge(@defaults, Map.new(options))
    options = Map.merge(%{now: &now/0, done: fn _ -> :ok end}, options)
    :ok = Files.private(options.runtime, options.owner)
    {:ok, %__MODULE__{options: options, start: Start.value(options.runtime)}, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    # Before the first pass, which may have to wait for Incus.
    with {:error, reason} <- Handover.announce(state.options.runtime, state.options.done),
         do: Logger.error("Could not write below the runtime directory: #{reason}")

    {:noreply, state |> last_list() |> compare()}
  end

  # A restart of the program alone goes on with the last list of this start of the machine.
  # It is checked like any other one.
  defp last_list(state) do
    with {:ok, text} <- Files.read(path(state), 0o600, state.options.owner),
         {:ok, list, state} <- accept(text, state) do
      %{state | list: list, text: text}
    else
      {:error, :enoent} ->
        state

      {:error, reason} ->
        Logger.warning("The last access list does not count any more: #{reason}")
        state
    end
  end

  @impl true
  def handle_call(:status, _, state), do: {:reply, report(state), state}

  def handle_call({:list, text}, from, state) do
    case accept(text, state) do
      {:ok, list, state} ->
        timer = Process.send_after(self(), {:answer, from}, state.options.answer)

        state =
          %{state | list: list, text: text}
          |> keep_text()
          |> Map.update!(:waiting, &[{from, timer} | &1])

        {:noreply, if(state.pass, do: prepare(state) |> elem(1), else: compare(state))}

      {:error, reason} ->
        Logger.warning("Refused an access list: #{reason}")
        {:reply, {:error, reason}, state}
    end
  end

  # From the pass. A move that is there already is one that an earlier pass made.
  def handle_call({:move, list, name, pair}, _, state) do
    {:reply, if(list == state.list, do: move(state, name, pair), else: {:error, :stale}), state}
  end

  defp accept(text, state) do
    %{seed: seed, gateway: gateway, now: now} = state.options
    {_, state} = open(state)

    with {:ok, authority} <- Authority.load(seed, gateway),
         {:ok, list} <- AccessList.accept(text, authority, state.start, state.seen, now.()) do
      base = state.base || (state.list && state.list.generation) || list.generation
      {:ok, list, %{state | seen: AccessList.seen(list), base: base}}
    end
  end

  # `/run` is in memory. Without this file only a restart of the program needs a new list.
  defp keep_text(state) do
    with {:error, reason} <- Files.replace(path(state), state.text),
         do: Logger.error("Could not keep the access list: #{reason}")

    state
  end

  defp path(state), do: Path.join(state.options.runtime, @list)

  defp move(state, name, pair) do
    %{directory: directory, owner: owner, done: done} = state.options

    with {:ok, record} <- Record.load(directory, owner),
         false <- moved?(record, name, pair),
         :ok <- if(name == :forget, do: Pair.remove(pair, directory), else: :ok),
         done.("before the record of #{name}"),
         {:ok, _} <- Record.move(record, name, pair, done) do
      :ok
    else
      true -> :ok
      error -> unwritten(error)
    end
  end

  defp moved?(record, :accept, pair), do: {pair, "accepted"} in record.pairs
  defp moved?(record, :forget, pair), do: not List.keymember?(record.pairs, pair, 0)

  defp unwritten({:error, reason}) do
    Logger.error("Could not write the state: #{inspect(reason)}")
    {:error, :state_damaged}
  end

  # Reads the disk, which counts more than anything in memory.
  defp open(state) do
    %{directory: directory, owner: owner, now: now} = state.options

    case State.open(directory, owner, now.()) do
      {:ok, record, present} ->
        validity = if match?({:error, _}, present), do: :not_valid, else: :valid
        state = %{state | seen: newest(record.seen, state.seen), base: nil}
        {{:ok, record, validity}, %{state | certificate: certificate(record, directory, owner)}}

      {:error, :state_damaged, found} ->
        record = State.record(directory, owner)
        state = %{state | seen: newest(record && record.seen, state.seen), certificate: nil}
        base = state.base || (state.list && state.list.generation)
        {{:damaged, record, found}, %{state | base: base}}
    end
  end

  defp newest(nil, seen), do: seen
  defp newest(seen, nil), do: seen
  defp newest(one, other), do: Enum.max_by([one, other], & &1.revision)

  defp certificate(record, directory, owner) do
    with {pair, _} <- Record.present(record) do
      not_after = Pair.not_after(pair, directory, owner)
      %{fingerprint: pair.fingerprint, generation: pair.generation, not_after: not_after}
    end
  end

  # What the list asks of the state directory: the numbers, and a pair if there is none of
  # its generation. If the disk takes nothing, the projects still follow the list.
  defp prepare(state) do
    case open(state) do
      {disk, %{list: nil} = state} ->
        {disk, state}

      {{:ok, record, _} = disk, state} ->
        written(
          State.prepare(record, state.list, state.options.now.(), state.options.done),
          disk,
          state
        )

      # The record is whole, so an ordinary replacement does it.
      {{:damaged, %Record{} = record, _} = disk, state} ->
        {pair, _} = Record.present(record)

        if state.list.generation > pair.generation,
          do:
            record
            |> State.prepare(state.list, state.options.now.(), state.options.done)
            |> written(disk, state),
          else: {disk, state}

      other ->
        other
    end
  end

  defp written({:ok, _}, _, state), do: open(state)

  defp written(error, disk, state) do
    unwritten(error)
    {disk, state}
  end

  defp compare(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    {disk, state} = prepare(state)
    %{list: list, options: options} = state
    keeper = self()

    pass = %Pass{
      options: options,
      state: for_pass(disk, state),
      list: list,
      new?: list != nil and state.compared != list.revision,
      authority?: match?({:ok, _}, Authority.load(options.seed, options.gateway)),
      known: state.known,
      commit: fn name, pair -> GenServer.call(keeper, {:move, list, name, pair}, :infinity) end
    }

    task = Task.async(fn -> Pass.run(pass) end)
    %{state | pass: {task.ref, list}, timer: nil}
  end

  defp for_pass({:ok, _, _} = disk, _), do: disk

  defp for_pass({:damaged, record, found}, state) do
    pairs = if(record, do: record.pairs, else: [])
    names = for {pair, _} <- pairs, do: Pair.name(pair)
    fingerprints = for {pair, _} <- pairs, do: pair.fingerprint
    # If the files name none any more, there is still the one of the last pass.
    ids = for(%{id: id} <- found, do: id) ++ List.wrap(state.known.id)
    names = Enum.uniq(names ++ Enum.map(ids, &Pair.name/1))
    {:damaged, names, fingerprints, over?(record, found, state)}
  end

  # Whether the list asks for a higher generation than any that is known here. A directory
  # that others can use is nothing that this program can repair.
  defp over?(nil, found, %{list: %{generation: generation}} = state) do
    %{directory: directory, owner: owner} = state.options
    known = for(%{generation: known} <- found, do: known)
    known = if known == [], do: [state.base], else: known
    generation > Enum.max(known) and Files.private(directory, owner) == :ok
  end

  defp over?(_, _, _), do: false

  @impl true
  def handle_info({ref, result}, %{pass: {ref, list}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(result, list, %{state | pass: nil})}
  end

  # A pass has no error that it raises on purpose.
  def handle_info({:DOWN, ref, :process, _, _}, %{pass: {ref, list}} = state),
    do: {:noreply, ended({:error, {:incus_unavailable, "stopped"}}, list, %{state | pass: nil})}

  def handle_info({:answer, from}, state) do
    {late, waiting} = Enum.split_with(state.waiting, &(elem(&1, 0) == from))
    for {from, _} <- late, do: GenServer.reply(from, {:ok, report(state)})
    {:noreply, %{state | waiting: waiting}}
  end

  def handle_info(:compare, %{pass: nil} = state), do: {:noreply, compare(state)}
  def handle_info(_, state), do: {:noreply, state}

  # A newer list has arrived. What this pass changed in Incus is still its own change, and
  # what it put back was one by hand.
  defp ended({:ok, found}, list, %{list: other} = state) when list != other,
    do: compare(%{state | known: found.known, corrected: corrected(found, state)})

  defp ended(_, list, %{list: other} = state) when list != other,
    do: compare(%{state | known: %{state.known | projects: nil}})

  defp ended(:start_over, _, state) do
    Logger.warning("The state was damaged. Starts over with a new certificate, as the list asks")

    case State.clear(state.options.directory, state.options.done) do
      :ok -> compare(state)
      error -> ended(unwritten(error), state.list, state)
    end
  end

  # Often enough for an entry that was just added, and for a change by hand at that moment.
  defp ended({:error, :changed}, _, %{tries: tries} = state) when tries < 5,
    do: compare(%{state | tries: tries + 1})

  defp ended({:error, reason}, _, state) do
    {reason, detail} =
      case reason do
        {reason, detail} -> {reason, detail}
        :changed -> {:incus_unavailable, "the entry changes all the time"}
        reason -> {reason, nil}
      end

    # Nobody knows what Incus made of the last request.
    known = %{state.known | projects: nil}
    state = %{state | reason: reason, detail: detail, known: known}
    # A pass that ends with this one has closed all of its own entries.
    state = if reason == :state_damaged, do: %{state | projects: [], skipped: []}, else: state
    finish(state, state.options.retry)
  end

  defp ended({:ok, found}, _, state) do
    corrected = corrected(found, state)
    state = Map.merge(state, Map.take(found, [:reason, :projects, :skipped, :known]))
    soon? = found.reason == :listener_unavailable
    wait = if soon?, do: state.options.retry, else: state.options.every
    finish(%{state | detail: nil, corrected: corrected, compared: revision(state)}, wait)
  end

  defp corrected(%{corrected: nil}, state), do: state.corrected
  defp corrected(%{corrected: kind}, state), do: %{at: state.options.now.(), kind: kind}

  defp finish(state, wait) do
    state = tell(%{state | tries: 0})
    answer = report(state)

    for {from, timer} <- state.waiting do
      Process.cancel_timer(timer)
      GenServer.reply(from, {:ok, answer})
    end

    %{state | waiting: [], timer: Process.send_after(self(), :compare, wait)}
  end

  # One line if anything is different from the last pass.
  defp tell(state) do
    now = {revision(state), state.reason, state.detail, state.projects, state.skipped}
    if now != state.told, do: Logger.info(line(state))
    %{state | told: now}
  end

  # The same revision always has the same contents, also if it was signed again.
  defp revision(state), do: state.list && state.list.revision

  defp line(state) do
    list = if state.list, do: "access list #{state.list.revision}", else: "no access list"
    skipped = for {project, why} <- state.skipped, do: "#{project} (#{why})"
    names = fn items -> if items == [], do: "none", else: Enum.join(items, ", ") end
    detail = if state.detail, do: " (#{state.detail})"

    head =
      cond do
        state.reason -> "Refused: #{state.reason}#{detail}"
        state.list -> "In force"
        true -> "Waiting"
      end

    "#{head}, #{list}, projects: #{names.(state.projects)}, left out: #{names.(skipped)}"
  end

  defp report(state) do
    {word, reason} = word(state)
    numbers = Map.take(state.seen || %{}, [:revision, :generation])
    skipped = for {project, why} <- state.skipped, do: %{project: project, reason: why}

    %{reason: reason, certificate: state.certificate, corrected: state.corrected}
    |> Map.merge(numbers)
    |> Map.reject(fn {_, value} -> value == nil end)
    |> Map.merge(%{state: word, start: state.start, projects: state.projects, skipped: skipped})
  end

  defp word(%{list: nil}), do: {"waiting", nil}
  defp word(%{list: %{revision: same}, compared: same, reason: nil}), do: {"ready", nil}

  # Until a pass has ended with this revision, nobody knows whether Incus has it.
  defp word(state), do: {"refused", state.reason || :incus_unavailable}

  defp now, do: System.system_time(:millisecond)
end
