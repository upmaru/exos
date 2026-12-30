defmodule ExOS.IncusAccess.Pass do
  @moduledoc """
  One comparison of Incus with the record and the list, and what follows from it. It runs at
  a start, with each list and once a minute. Each time it does the same:

  1. Remove what the list revokes.
  2. Find the entry of the present pair. Add it if Incus never had it.
  3. Remove the entries of replaced pairs, and then their files.
  4. Set name, restriction and projects of the entry, and read it back. Without a list, or
     with a reason to refuse, there are no projects.
  5. Check the listener.
  6. Give the provider the pair and the address, or withdraw them.

  If it cannot go on because of a file, it closes all of its own entries before it ends. So
  `state_damaged` always means that no project is open, as far as anything here still says
  which entries are its own.

  It keeps nothing. A stop at any point is an unfinished comparison, and the next one does
  the rest. So the provider never gets a pair before its entry is as it has to be, and a
  new certificate never covers a project while Incus still takes the old one.

  An entry is its own if it has exactly the name or exactly the fingerprint of a pair in the
  record. It changes no other entry, except for step 1.
  """

  require Logger

  alias ExOS.IncusAccess.{AccessList, Handover, Incus, Listener, Pair, Record}

  @enforce_keys [:options, :state, :list, :new?, :authority?, :known, :commit]
  defstruct @enforce_keys

  @typedoc """
  - `state`: what is on the disk. A damaged one says which entries are its own, and whether
    the list asks to start over.
  - `new?`: whether this list was not compared before.
  - `known`: what the last pass found out about the same pair, so that a change by hand is
    told from a change of its own.
  - `commit`: moves a pair in the record. Only its owner writes there.
  """
  @type t :: %__MODULE__{
          options: map(),
          state:
            {:ok, Record.t(), :valid | :not_valid}
            | {:damaged, names :: [String.t()], fingerprints :: [String.t()], over? :: boolean()},
          list: AccessList.t() | nil,
          new?: boolean(),
          authority?: boolean(),
          known: %{id: String.t() | nil, projects: [String.t()] | nil, exchanged?: boolean()},
          commit: (atom(), Pair.t() -> :ok | {:error, :stale | :state_damaged})
        }

  @type kind :: :projects | :name | :restricted
  @type skipped :: {String.t(), :missing | :unrestricted}
  @type result :: %{
          reason: atom() | nil,
          projects: [String.t()],
          skipped: [skipped()],
          corrected: kind() | nil,
          known: map()
        }

  @nobody %{id: nil, projects: nil, exchanged?: false}

  @doc "What is known before the first pass."
  def nobody, do: @nobody

  @doc """
  Runs one. `:start_over` means that the entries of a damaged state are gone, so that its
  files can go too. After `:changed` everything has to be read again: it added the entry, or
  somebody changed one between two requests. `:stale` means that a newer list has arrived.
  """
  @spec run(t()) ::
          {:ok, result()}
          | :start_over
          | {:error, :changed | :stale | :state_damaged | {:incus_unavailable, String.t()}}
  def run(pass) do
    with {:ok, incus} <- Incus.connect(pass.options.socket, pass.options.done),
         {:ok, entries} <- Incus.certificates(incus),
         {:ok, entries} <- revoke(pass, incus, entries),
         do: pass.state |> compare(pass, incus, entries) |> closed(pass, incus)
  end

  # The entries of replaced pairs too, and the one that this pass may have added.
  defp closed({:error, :state_damaged} = damaged, pass, incus) do
    with {:ok, entries} <- Incus.certificates(incus),
         :ok <- entries |> own(pass.state) |> each(&close(incus, &1)),
         do: damaged
  end

  defp closed(result, _, _), do: result

  # The state directory is damaged. The entries stay until the owner asks to start over.
  defp compare({:damaged, names, fingerprints, false}, pass, incus, entries) do
    own = own(entries, names, fingerprints)
    with :ok <- withdraw(pass), :ok <- each(own, &close(incus, &1)), do: result(:state_damaged)
  end

  defp compare({:damaged, names, fingerprints, true}, pass, incus, entries) do
    own = own(entries, names, fingerprints)
    with :ok <- withdraw(pass), :ok <- delete(incus, own), do: :start_over
  end

  defp compare({:ok, record, validity}, pass, incus, entries) do
    case Record.present(record) do
      # Without a list there is nothing to do yet. With one, the disk took no pair.
      nil ->
        with :ok <- withdraw(pass), do: result(pass.list && :state_damaged)

      {pair, state} ->
        own = own(entries, [Pair.name(pair)], [pair.fingerprint])

        with {:ok, state} <- found(pass, pair, state, own),
             {:ok, found} <- entry(pass, incus, {pair, state, validity}, own),
             :ok <- retire(pass, incus, record, entries),
             do: finish(found, pass, incus, pair)
    end
  end

  # An earlier run was stopped after Incus had taken the entry.
  defp found(pass, pair, "made", [_ | _]) do
    with :ok <- pass.commit.(:accept, pair), do: {:ok, "accepted"}
  end

  defp found(_, _, state, _), do: {:ok, state}

  # Whether the entry of the present pair can be used, or why there is none.
  defp entry(pass, incus, {pair, state, validity}, own) do
    mine = Enum.find(own, &(&1["fingerprint"] == pair.fingerprint))

    cond do
      pass.list && pair.fingerprint in pass.list.revoked ->
        with :ok <- delete(incus, own), do: {:ok, {:refused, :entry_removed}}

      # Somebody else has the key of an entry with this name.
      Enum.any?(own, &(&1 != mine)) ->
        with :ok <- delete(incus, own), do: {:ok, {:refused, :entry_exchanged}}

      mine ->
        {:ok, validity}

      true ->
        no_entry(pass, incus, {pair, state, validity})
    end
  end

  # Incus had it. Somebody may have wanted to stop ExOS, so it is not added again.
  defp no_entry(%{known: %{id: id, exchanged?: true}}, _, {%{id: id}, "accepted", _}),
    do: {:ok, {:refused, :entry_exchanged}}

  defp no_entry(_, _, {_, "accepted", _}), do: {:ok, {:refused, :entry_removed}}
  defp no_entry(_, _, {_, "made", :not_valid}), do: {:ok, {:refused, :not_valid}}

  # The next comparison finds it.
  defp no_entry(pass, incus, {pair, "made", :valid}),
    do: with(:ok <- add(pass, incus, pair), do: {:error, :changed})

  defp add(pass, incus, pair) do
    %{directory: directory, owner: owner} = pass.options

    case Pair.certificate(pair, directory, owner) do
      {:ok, certificate} -> Incus.add(incus, Pair.name(pair), certificate)
      _ -> {:error, :state_damaged}
    end
  end

  # Entry, files, record. So the record names a pair as long as anything of it is left.
  defp retire(pass, incus, record, entries) do
    each(for({pair, "replaced"} <- record.pairs, do: pair), fn pair ->
      own = own(entries, [Pair.name(pair)], [pair.fingerprint])
      with :ok <- withdraw(pass), :ok <- delete(incus, own), do: pass.commit.(:forget, pair)
    end)
  end

  defp finish({:refused, reason}, pass, _incus, pair) do
    known = %{@nobody | id: pair.id, exchanged?: reason == :entry_exchanged}
    with :ok <- withdraw(pass), do: result(reason, %{known: known})
  end

  defp finish(:not_valid, pass, incus, pair), do: nothing(:not_valid, pass, incus, pair)

  # The list asks for another certificate, and the disk did not take one. The present one
  # may be what the owner wants to be rid of.
  defp finish(:valid, %{list: %{generation: asked}} = pass, incus, %{generation: present} = pair)
       when asked > present,
       do: nothing(:state_damaged, pass, incus, pair)

  defp finish(:valid, pass, incus, pair) do
    listed = if(pass.list && pass.authority?, do: pass.list.projects, else: [])

    # If a change still cannot be announced, no project is opened first.
    with :ok <- written(Handover.announce(pass.options.runtime, pass.options.done)),
         {:ok, projects} <- ask(incus, listed),
         {:ok, set} <- set(pass, incus, pair, projects),
         {:ok, reason} <- hand_over(pass, incus, pair) do
      skipped = for {project, why} <- projects, why != :restricted, do: {project, why}
      reason = if pass.authority?, do: reason, else: :no_authority
      result(reason, Map.put(set, :skipped, skipped))
    end
  end

  defp nothing(reason, pass, incus, pair) do
    with {:ok, set} <- set(pass, incus, pair, []), :ok <- withdraw(pass), do: result(reason, set)
  end

  defp ask(incus, names) do
    Enum.reduce_while(Enum.reverse(names), {:ok, []}, fn name, {:ok, found} ->
      case Incus.project(incus, name) do
        {:error, _} = error -> {:halt, error}
        answer -> {:cont, {:ok, [{name, answer} | found]}}
      end
    end)
  end

  # Writes with the ETag of what it read, and ends only with a reading that is right.
  defp set(pass, incus, pair, projects) do
    wanted = %{
      "name" => Pair.name(pair),
      "type" => "client",
      "restricted" => true,
      "projects" => for({project, :restricted} <- projects, do: project)
    }

    with {:ok, first, last} <- settle(incus, pair.fingerprint, wanted) do
      in_force = projects(last)

      {:ok,
       %{
         projects: in_force,
         corrected: by_hand(first, wanted, pass.known, pair, Map.new(projects)),
         known: %{@nobody | id: pair.id, projects: in_force}
       }}
    end
  end

  defp settle(incus, fingerprint, wanted, first \\ nil, tries \\ 4) do
    with {:ok, entry, etag} <- Incus.certificate(incus, fingerprint) do
      first = first || entry
      right? = Enum.all?(wanted, fn {field, value} -> field(entry, field) == value end)

      with false <- right?,
           result when result in [:ok, {:error, :changed}] <-
             write(incus, entry, wanted, etag, tries) do
        settle(incus, fingerprint, wanted, first, tries - 1)
      else
        true -> {:ok, first, entry}
        error -> error
      end
    end
  end

  defp write(_, _, _, _, 0),
    do: {:error, {:incus_unavailable, "the entry does not stay as it was written"}}

  defp write(incus, entry, wanted, etag, _), do: Incus.update(incus, entry, wanted, etag)

  defp field(entry, "projects"), do: projects(entry)
  defp field(entry, field), do: entry[field]

  # What was put back. The most serious one counts, and the log has all of them. Another
  # type than `client` has no restrictions, so it counts as one that was lifted.
  defp by_hand(entry, wanted, known, pair, asked) do
    kinds =
      for {kind, true} <- [
            restricted: entry["restricted"] != true or entry["type"] != "client",
            name: entry["name"] != wanted["name"],
            projects:
              projects(entry) != wanted["projects"] and known.id == pair.id and
                projects?(projects(entry), known.projects, asked)
          ],
          do: kind

    if kinds != [],
      do: Logger.warning("Corrected in Incus after a change by hand: #{Enum.join(kinds, ", ")}")

    List.first(kinds)
  end

  # Incus itself takes a deleted project off. After a start nobody knows what was set.
  defp projects?(_, nil, _), do: false

  defp projects?(now, before, asked),
    do:
      now -- before != [] or
        Enum.any?(before -- now, &(asked[&1] in [:restricted, :unrestricted]))

  # If nobody answers, the provider keeps what it has, because it checks the certificate
  # itself. If somebody else answers, it may not even start.
  defp hand_over(pass, incus, pair) do
    %{url: url, runtime: runtime, directory: directory, done: done} = pass.options

    case Listener.check(url, incus.address, incus.fingerprint) do
      :ok ->
        directory = Path.join(directory, Pair.directory(pair))

        given = Handover.give(runtime, url, incus.fingerprint, directory, done)
        with :ok <- written(given), do: {:ok, nil}

      {:error, :listener_unavailable} ->
        {:ok, :listener_unavailable}

      {:error, reason} ->
        reason = if reason == :other_certificate, do: :listener_unavailable, else: reason
        with :ok <- withdraw(pass), do: {:ok, reason}
    end
  end

  # An access list can remove an entry of another such program, but never that of a person.
  defp revoke(%{list: nil}, _, entries), do: {:ok, entries}

  defp revoke(pass, incus, entries) do
    own = own_fingerprints(pass.state)
    revoked = Enum.filter(entries, &(&1["fingerprint"] in (pass.list.revoked -- own)))
    {made, others} = Enum.split_with(revoked, &made_by_exos?/1)

    for entry <- others,
        pass.new?,
        do: Logger.warning("Not removed, because it is not of ExOS: #{entry["fingerprint"]}")

    with :ok <- delete(incus, made), do: {:ok, entries -- made}
  end

  defp made_by_exos?(entry),
    do:
      entry["type"] == "client" and entry["restricted"] == true and
        String.starts_with?(entry["name"], "exos-incus:")

  defp own_fingerprints({:ok, record, _}),
    do: for({pair, _} <- record.pairs, do: pair.fingerprint)

  defp own_fingerprints({:damaged, _, fingerprints, _}), do: fingerprints

  defp own(entries, {:ok, record, _}) do
    pairs = for {pair, _} <- record.pairs, do: pair
    own(entries, Enum.map(pairs, &Pair.name/1), Enum.map(pairs, & &1.fingerprint))
  end

  defp own(entries, {:damaged, names, fingerprints, _}), do: own(entries, names, fingerprints)

  defp own(entries, names, fingerprints),
    do: Enum.filter(entries, &(&1["name"] in names or &1["fingerprint"] in fingerprints))

  # Only its projects and its restriction. What else is wrong stays for whoever looks.
  defp close(incus, entry) do
    wanted = %{"restricted" => true, "projects" => []}
    with {:ok, _, _} <- settle(incus, entry["fingerprint"], wanted), do: :ok
  end

  defp delete(incus, entries) do
    each(entries, fn entry ->
      with :ok <- Incus.delete(incus, entry["fingerprint"]),
           do: Logger.info("Removed from Incus: #{entry["name"]} (#{entry["fingerprint"]})")
    end)
  end

  defp withdraw(pass),
    do: written(Handover.withdraw(pass.options.runtime, pass.options.done))

  defp written(:ok), do: :ok

  defp written({:error, reason}) do
    Logger.error("Could not write below the runtime directory: #{reason}")
    {:error, :state_damaged}
  end

  defp projects(entry), do: Enum.sort(entry["projects"] || [])

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp result(reason, found \\ %{}) do
    empty = %{projects: [], skipped: [], corrected: nil, known: @nobody}
    {:ok, empty |> Map.merge(found) |> Map.put(:reason, reason)}
  end
end
