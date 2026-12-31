defmodule ExOS.Policy.Store do
  @moduledoc """
  Verifies, activates and keeps the deployment policy.

  `activate/2`, `activate_owner_grants/3` and `confirm/2` are the trusted
  administrative path. Only `ExOS.Policy.OwnerGrants` connects one of them to a route,
  and operation input never reaches them. One process runs them in order. Each
  activation is one transaction, so readers see the previous policy or the new one.

  `current/0` selects the latest revisions from the database. Inside the journal
  writer's transaction it sees every activation that committed before. The store
  caches verified documents by row ID. Before a local activation it drops those
  copies so the comparison and later admissions verify the stored revisions.
  It refuses while there is no usable policy:

    * `:policy_unconfigured`, `:policy_settings_invalid`: no valid mode is configured.
    * `:policy_host_unknown`: the policy is for the host of the seed, and there is no
      usable seed.
    * `:policy_incomplete`: a document of the mode is missing.
    * `:policy_unconfirmed`: an enrolled host restarted and has not proved that its
      policy is still the current one.
    * `:clock_unreliable`: the clock moved behind its persisted high-water mark, or the
      mark could not be saved.
    * `:policy_not_valid`: the policy expired or is not valid yet.
    * `:enrollment_ended`, `:enrollment_lost`: the host needs a new enrollment
      generation.
    * `:policy_untrusted`, `:policy_unavailable`: stored policy does not verify, or
      the database cannot be read, or this process is starting.

  Without a configured mode the process does not start.

  Without a configured target the policy is for the host ID of the seed. Every read
  compares the two, so a policy never counts for another host. When the seed names
  another one, the installation ends. While there is no usable seed it is kept, and it is
  in force again once the seed names its host.

  With a configured `file` the host delivers its baseline or standalone document there.
  This process looks at it each time it opens the policy, so at a start before ExOS takes
  requests, and reads it again within five seconds after it was replaced. Each time it
  writes a report. Nothing that is wrong with the file changes the stored policy. The
  document that is already active is skipped: a file that is still there proves nothing, so
  it must not lift a stop because of the clock. See `ExOS.Policy.Delivery`.
  """

  use GenServer
  require Logger

  import Ecto.Query

  alias ExOS.Gateway.Keys
  alias ExOS.{Journal, Lifecycle, Normals, Policy, Repo}
  alias ExOS.Journal.{Content, Writer}

  alias ExOS.Policy.{
    Authority,
    Containment,
    Continuity,
    Delivery,
    Document,
    Installation,
    Namespaces,
    Revision,
    Settings
  }

  @tick :timer.seconds(30)
  @look :timer.seconds(5)
  @challenge_ms 300_000
  @confirmation_window_ms 300_000
  @unavailable {:error, :policy_unavailable}
  # Columns of the installation that stop its policy until a refresh.
  @holds [:clock_suspect, :refresh_required]

  @typedoc """
  The signed request behind owner grants: its gateway and target, the time in Unix
  milliseconds by which it has to commit, and metadata for the journal entry.
  """
  @type request :: %{
          optional(:gateway) => String.t(),
          optional(:target) => String.t(),
          optional(:deadline) => integer(),
          optional(:metadata) => map()
        }

  @typedoc "The newest stored documents, and the policy they make or why they make none."
  @type snapshot :: %{
          mode: Policy.mode(),
          target: String.t(),
          installation: String.t(),
          documents: [Document.t()],
          policy: {:ok, Policy.t()} | {:error, atom()}
        }

  @type refusal :: {:error, atom()} | {:error, {:outside_baseline, [Containment.excess()]}}

  @doc false
  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: __MODULE__)

  @doc "Returns the policy in force now, or the reason there is none."
  @spec current() :: {:ok, Policy.t()} | {:error, atom()}
  def current, do: with({:ok, %{policy: policy}} <- snapshot(), do: policy)

  @doc "Whether the deployment configures a policy mode, valid or not."
  @spec configured?() :: boolean()
  def configured?, do: status() != {:error, :policy_unconfigured}

  @doc "The configured mode, also while its policy is not in force, or `nil` without a valid one."
  @spec mode() :: Policy.mode() | nil
  def mode, do: lookup(:mode)

  @doc "Returns the stored documents together with what `current/0` makes of them."
  @spec snapshot() :: {:ok, snapshot()} | {:error, atom()}
  def snapshot do
    opening = opening()
    result = read()

    # The process holds a part of the answer. If it ended or opened the policy again in
    # between, that part is lost and looks like a policy that is not in force.
    if opening() == opening, do: result, else: @unavailable
  end

  defp opening, do: {:ets.whereis(__MODULE__), lookup(:opening)}

  defp read do
    with {:ok, settings, id} <- status(),
         %Installation{ended_at: nil} = installation <- Repo.get(Installation, id),
         {:ok, documents} <- active_documents(settings, id) do
      {:ok,
       %{
         mode: settings.mode,
         target: settings.target,
         installation: id,
         documents: documents,
         policy: in_force(settings.mode, installation, documents)
       }}
    else
      {:error, _} = error -> error
      _ -> @unavailable
    end
  rescue
    exception ->
      Logger.error("Policy read failed with #{inspect(exception.__struct__)}")
      @unavailable
  catch
    :exit, _ -> @unavailable
  end

  defp in_force(mode, installation, documents) do
    now = clock()

    with {:ok, policy} <- Policy.compose(mode, installation.id, documents),
         :ok <- usable(installation, documents, now) do
      if Enum.all?(documents, &Document.valid_at?(&1, now)),
        do: {:ok, policy},
        else: {:error, :policy_not_valid}
    end
  end

  @doc """
  Activates a baseline, central or standalone document from the trusted provisioner.
  Central policy needs the authority's signature over the exact bytes. The same
  revision with the same digest is `{:ok, :unchanged}`.
  """
  @spec activate(binary(), Authority.signature() | nil) ::
          {:ok, :activated | :unchanged} | refusal()
  def activate(document, signature \\ nil), do: call({:activate, document, signature})

  @doc """
  Activates owner grants declared by `principal`, whose identity the caller has
  verified. The active baseline has to name that principal as an owner and allow
  every entry. The journal entry of the change commits together with it.

  `:policy_unavailable` can also mean that the answer was lost. Look at `snapshot/0`,
  or repeat the same document.
  """
  @spec activate_owner_grants(binary(), String.t(), request()) ::
          {:ok, :activated | :unchanged} | refusal()
  def activate_owner_grants(document, principal, request \\ %{}),
    do: call({:owner_grants, document, principal, request})

  @doc """
  Starts an online refresh. The authority signs its current revision together with
  the returned values. A new challenge replaces the previous one.
  """
  @spec challenge() :: {:ok, map()} | {:error, atom()}
  def challenge, do: call(:challenge)

  @doc "Completes an online refresh with the authority's signed answer to the challenge."
  @spec confirm(binary(), Authority.signature()) :: :ok | {:error, atom()}
  def confirm(payload, signature), do: call({:confirm, payload, signature})

  defp call(request) do
    GenServer.call(__MODULE__, request, 15_000)
  catch
    :exit, {:noproc, _} -> {:error, :policy_unconfigured}
    :exit, _ -> @unavailable
  end

  # Reads run in the caller, so an admission inside the journal writer never waits
  # for this process, which may itself be waiting for the writer.

  defp status do
    case lookup(:status) do
      {:ready, settings, id} -> with {:ok, _} <- located(settings), do: {:ok, settings, id}
      {:error, _} = error -> error
      nil -> if starting?(), do: @unavailable, else: {:error, :policy_unconfigured}
    end
  end

  # The seed can change at any time, and this process learns of it a moment later.
  defp located(settings) do
    with true <- lookup(:follows_seed) == true,
         {:ok, host} when host != settings.target <- seed_host() do
      @unavailable
    else
      {:error, _} = error -> error
      _ -> {:ok, settings}
    end
  end

  defp seed_host do
    case Keys.current() do
      {:ok, %{host_id: host}} -> {:ok, host}
      # The keys are there again in a moment.
      {:error, :keys_unavailable} -> @unavailable
      {:error, _} -> {:error, :policy_host_unknown}
    end
  end

  # A configured process that is not there, or not ready, was just started or restarted.
  defp starting?, do: Application.get_env(:exos, __MODULE__, []) != []

  defp usable(installation, documents, now) do
    bound? = Enum.any?(documents, &clock_bound?/1)

    cond do
      bound? and now < installation.clock_high_water ->
        GenServer.cast(__MODULE__, :clock_moved_back)
        {:error, :clock_unreliable}

      bound? and (installation.clock_suspect != 0 or lookup(:clock_suspect) != nil) ->
        {:error, :clock_unreliable}

      lookup(:usable) == true ->
        :ok

      true ->
        {:error, :policy_unconfirmed}
    end
  end

  defp clock_bound?(document),
    do: not is_nil(document.expires_at) or not is_nil(document.not_before)

  defp active_documents(settings, id) do
    id
    |> active_revisions()
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, documents} ->
      case load(settings, row) do
        {:ok, document} -> {:cont, {:ok, [document | documents]}}
        error -> {:halt, error}
      end
    end)
  end

  defp active_revisions(id) do
    newest =
      from r in Revision,
        where: r.installation_id == ^id,
        group_by: r.kind,
        select: %{kind: r.kind, revision: max(r.revision)}

    Repo.all(
      from r in Revision,
        join: n in subquery(newest),
        on: n.kind == r.kind and n.revision == r.revision,
        where: r.installation_id == ^id,
        select: struct(r, [:id, :kind, :revision, :digest])
    )
  end

  # The store never updates a revision. A reader without a verified copy
  # checks the stored bytes itself.
  defp load(settings, %Revision{id: id} = row) do
    case lookup({:document, id}) do
      nil -> verified(settings, row, Repo.get(Revision, id))
      document -> {:ok, document}
    end
  end

  defp verified(settings, row, stored) do
    with {:ok, document} <- Document.parse(stored.document),
         true <-
           {document.kind, document.revision, document.digest, document.target} ==
             {row.kind, row.revision, row.digest, settings.target},
         :ok <- authentic(settings, document, stored.document, signature(stored)) do
      {:ok, document}
    else
      _ -> {:error, :policy_untrusted}
    end
  end

  # Only the store can evict copies from the protected table. Do this before
  # calling the writer so even an admission queued right behind a failed
  # comparison cannot see the old copy. Recheck both layers together.
  defp forget_local(:central), do: :ok

  defp forget_local(_) do
    :ets.match_delete(__MODULE__, {{:document, :_}, :_})
    :ok
  end

  defp cache_active(%{settings: settings, installation: id}) do
    rows = active_revisions(id)

    for row <- rows,
        {:ok, document} <- [load(settings, row)],
        do: put({:document, row.id}, document)

    for [cached] <- :ets.match(__MODULE__, {{:document, :"$1"}, :_}),
        cached not in Enum.map(rows, & &1.id),
        do: :ets.delete(__MODULE__, {:document, cached})

    :ok
  rescue
    _ -> :ok
  catch
    # Also after an activation has committed, which must not look like a failure then.
    :exit, _ -> :ok
  end

  defp signature(%Revision{key_id: nil}), do: nil

  defp signature(%Revision{key_id: key_id, signature: signature}),
    do: %{key_id: key_id, signature: Base.url_decode64!(signature, padding: false)}

  # A baseline or local policy is authenticated by the path it arrives on.
  defp authentic(settings, %Document{kind: :central} = document, bytes, signature) do
    if document.generation == settings.generation and document.issuer == settings.issuer,
      do: Authority.verify_policy(settings, bytes, signature),
      else: {:error, :policy_untrusted}
  end

  defp authentic(_, _, _, _), do: :ok

  defp lookup(key) do
    case :ets.lookup(__MODULE__, key) do
      [{_, value}] -> value
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp clock, do: (lookup(:clock) || (&system_time/0)).()
  defp system_time, do: System.os_time(:millisecond)

  @impl true
  def init(options) do
    case Keyword.pop(options, :clock, &system_time/0) do
      {_, []} ->
        :ignore

      {clock, options} ->
        :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
        put(:clock, clock)
        :ok = Keys.subscribe()
        Process.send_after(self(), :tick, @tick)
        if options[:file], do: Process.send_after(self(), :look, @look)
        # A report is never from an earlier run, also if this one cannot write its own.
        if options[:file] && options[:report], do: Delivery.remove(options[:report])

        {:ok,
         open(%{
           options: options,
           settings: nil,
           installation: nil,
           challenge: nil,
           delivered: nil,
           mark: nil,
           valid_from: nil
         })}
    end
  end

  defp put(key, value), do: :ets.insert(__MODULE__, {key, value})

  # Selecting the installation ends one that the configuration no longer describes.
  defp open(state) do
    # A read that comes later finds no policy, and one that is under way finds another opening.
    put(:status, @unavailable)
    put(:opening, make_ref())
    put(:usable, false)

    with {:ok, settings} <- Settings.parse(state.options),
         true <- put(:mode, settings.mode),
         {:ok, settings} <- locate(settings),
         {:ok, %Installation{} = installation} <-
           write(fn check -> {:ok, select_installation(settings, clock(), check)} end),
         evidence when not is_tuple(evidence) or elem(evidence, 1) != :enrollment_lost <-
           Continuity.check(settings, installation.id) do
      put(:usable, resumes?(settings, installation, evidence))
      # The stored policy can be older than the file, so nobody reads it before this.
      state = deliver(%{state | settings: settings, installation: installation.id})
      # Readers rely on everything above from here on.
      put(:status, {:ready, settings, installation.id})
      cache_active(state)

      # A clock that is behind at start may still be corrected before the first use.
      if clock() >= installation.clock_high_water, do: save_clock(state)
      state
    else
      {:ok, reason} when is_atom(reason) -> refuse(state, reason)
      {:error, reason} -> refuse(state, reason)
    end
  rescue
    exception -> failed(state, inspect(exception.__struct__))
  catch
    :exit, _ -> failed(state, "an exit")
  end

  # The next tick tries again.
  defp failed(state, kind) do
    Logger.error("Policy start failed with #{kind}")
    refuse(state, :policy_unavailable)
  end

  defp locate(%Settings{target: nil} = settings) do
    put(:follows_seed, true)
    with {:ok, host} <- seed_host(), do: {:ok, %{settings | target: host}}
  end

  defp locate(settings), do: {:ok, settings}

  defp refuse(state, reason) do
    Logger.error("No deployment policy can be used (#{reason})")
    put(:status, {:error, reason})
    deliver(%{state | settings: nil, installation: nil})
  end

  # Looks at the file of the host, takes its document and writes the report.
  defp deliver(%{options: options} = state) do
    if file = options[:file] do
      # Before the file is read, so that one which replaces it from here on has another mark.
      state = %{state | mark: Delivery.mark(file, clock()), valid_from: nil}

      case Delivery.read(file, Keyword.get(options, :owner, 0)) do
        {:ok, bytes} ->
          outcome = take(state, bytes)
          report(%{state | valid_from: valid_from(outcome, bytes)}, outcome, hex(bytes))

        :missing ->
          report(state, :missing, nil)

        {:error, reason} ->
          report(state, {:refused, reason}, nil)
      end
    else
      state
    end
  end

  # When a document that came too early can be taken. One that has expired never can.
  defp valid_from({:refused, :policy_not_valid}, bytes) do
    {:ok, %{not_before: from, expires_at: until}} = Document.parse(bytes)
    if is_nil(until) or clock() < until, do: from
  end

  defp valid_from(_, _), do: nil

  # Reads the file again only if it was replaced, or if its time has come.
  defp look(%{options: options, mark: mark, valid_from: from} = state) do
    now = clock()

    if mark == nil or Delivery.mark(options[:file], now) != mark or (from && now >= from),
      do: deliver(state),
      else: state
  end

  defp hex(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp take(%{settings: nil}, _) do
    {:error, reason} = lookup(:status)
    {:refused, reason}
  end

  defp take(state, bytes) do
    result =
      safely(fn ->
        with {:ok, document} <- Document.parse(bytes),
             :ok <- provisioned(state.settings, document),
             {:ok, change} <- newer(state, document),
             :ok <- take(change, state, document, bytes),
             do: {:ok, document}
      end)

    case result do
      {:ok, document} -> {:active, document}
      {:error, reason} -> {:refused, reason}
    end
  end

  # An unchanged document is no refresh. `install/5` would make one of it.
  defp take(:unchanged, state, document, _) do
    forget_local(document.kind)
    with {:ok, _} <- active_documents(state.settings, state.installation), do: cache_active(state)
  end

  defp take(:activated, state, document, bytes) do
    with {:ok, _} <- install(state, document, bytes, nil), do: :ok
  end

  # Runs in the transaction of the activation.
  defp delivered(_, :unchanged), do: {:ok, nil}
  defp delivered(%{kind: :central}, _), do: {:ok, nil}

  defp delivered(document, :activated) do
    entry = %{
      kind: "policy",
      target: document.target,
      principal: "system:exos",
      metadata: %{
        "event" => Atom.to_string(document.kind),
        "revision" => document.revision,
        "digest" => document.digest
      }
    }

    Journal.append_in_transaction(entry, System.os_time(:millisecond))
  end

  defp report(%{options: options} = state, outcome, sha256) do
    {outcome, stored} = known(state, outcome)

    report =
      Map.merge(stored, %{
        mode: options[:mode],
        target: host(state),
        document: outcome,
        sha256: sha256
      })

    if state.delivered != outcome, do: note(outcome)
    write_report(options, report)
    %{state | delivered: outcome}
  end

  # An active document is the stored one and has the highest revision. This needs no read,
  # which could fail and make an activation that has committed look like a refusal.
  defp known(_, {:active, document}) do
    active = Map.take(document, [:revision, :digest])
    {:active, %{active: active, highest_revision: document.revision}}
  end

  defp known(state, outcome) do
    case safely(fn -> {:ok, stored(state)} end) do
      {:ok, stored} -> {outcome, stored}
      # What is stored is not known now. The next tick looks again.
      _ -> {{:refused, :policy_unavailable}, stored(nil)}
    end
  end

  defp stored(%{settings: %{mode: mode} = settings, installation: id}) do
    active = Enum.find(active_revisions(id), &(&1.kind == mode))

    used =
      last_used(%{kind: mode, issuer: settings.issuer, target: settings.target, generation: 0})

    %{
      active: active && Map.take(active, [:revision, :digest]),
      highest_revision: used && used.revision
    }
  end

  defp stored(_), do: %{active: nil, highest_revision: nil}

  defp host(%{settings: %Settings{target: target}}), do: target

  defp host(%{options: options}) do
    case {options[:target], seed_host()} do
      {nil, {:ok, host}} -> host
      {target, _} -> target
    end
  end

  # The format has no name for another mode. The log names the refusal of the settings.
  defp write_report(options, %{mode: mode} = report) when mode in [:baseline, :standalone] do
    with path when is_binary(path) <- options[:report],
         {:error, reason} <- Delivery.write_report(path, report),
         do: Logger.error("The policy report cannot be written (#{inspect(reason)})")
  end

  defp write_report(_, _), do: :ok

  defp note(:active), do: Logger.info("The delivered policy document is active")
  defp note(:missing), do: Logger.warning("The host has delivered no policy document")

  defp note({:refused, reason}),
    do: Logger.error("The delivered policy document is refused (#{reason})")

  defp select_installation(settings, now, check) do
    identity = Map.take(settings, [:mode, :issuer, :target, :generation])
    open = Repo.one(from i in Installation, where: is_nil(i.ended_at))

    if open && Map.take(open, Map.keys(identity)) == identity do
      open
    else
      if open, do: end_installation(open, now, check)

      if settings.mode == :enrolled and generation_used?(settings) do
        :enrollment_ended
      else
        %Installation{clock_high_water: now, started_at: now}
        |> Map.merge(identity)
        |> Repo.insert!()
      end
    end
  end

  # The selection and the entry of this transition commit together.
  defp end_installation(open, now, check) do
    {:ok, ended} = Lifecycle.transition_in_transaction(open, :system, "end")

    if open.mode == :baseline do
      :ok = Normals.withdraw_unless(fn _ -> false end, System.os_time(:millisecond), check)
    end

    ended |> Ecto.Changeset.change(ended_at: now) |> Repo.update!()
  end

  defp generation_used?(%{issuer: issuer, target: target, generation: generation}) do
    Repo.exists?(
      from i in Installation,
        where: i.mode == :enrolled and i.issuer == ^issuer and i.target == ^target,
        where: i.generation >= ^generation
    )
  end

  # After a restart an enrolled host needs evidence for exactly the stored revision.
  # A suspect clock concerns only documents with a validity window (`usable/3`).
  defp resumes?(_, %{refresh_required: required}, _) when required != 0, do: false

  defp resumes?(%{mode: :enrolled}, installation, {:ok, held}) do
    case active_revisions(installation.id) do
      [%{revision: revision, digest: digest}] -> held == {revision, digest}
      _ -> false
    end
  end

  defp resumes?(settings, _, _), do: settings.mode != :enrolled

  @impl true
  # A change must not go to the host of a seed that is not the current one any more.
  def handle_call(request, _from, state) do
    state = follow(state)

    if state.settings, do: answer(request, state), else: {:reply, lookup(:status), state}
  end

  defp answer({:activate, bytes, signature}, state) do
    result =
      guarded(fn ->
        with {:ok, document} <- Document.parse(bytes),
             :ok <- provisioned(state.settings, document),
             :ok <- signed(document, state.settings, bytes, signature),
             do: install(state, document, bytes, signature)
      end)

    # The report names the active document, which is another one now.
    {:reply, result, if(result == {:ok, :activated}, do: deliver(state), else: state)}
  end

  defp answer({:owner_grants, bytes, principal, request}, state) do
    result =
      guarded(fn ->
        with {:ok, baseline} <- designated(state, principal, request),
             {:ok, document} <- Document.parse(bytes),
             :ok <- declared(document, principal, baseline),
             do: declare(state, {document, bytes}, baseline, request)
      end)

    {:reply, result, state}
  end

  defp answer(:challenge, %{settings: %{mode: :enrolled} = settings} = state) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    challenge = %{
      "issuer" => settings.issuer,
      "target" => settings.target,
      "generation" => settings.generation,
      "installation" => state.installation,
      "nonce" => nonce
    }

    deadline = System.monotonic_time(:millisecond) + @challenge_ms
    {:reply, {:ok, challenge}, %{state | challenge: {challenge, deadline}}}
  end

  defp answer({:confirm, payload, signature}, %{settings: %{mode: :enrolled}} = state) do
    case Authority.verify_confirmation(state.settings, payload, signature) do
      {:ok, statement} ->
        {:reply, confirmed(state, statement), %{state | challenge: nil}}

      error ->
        {:reply, error, state}
    end
  end

  defp answer(_, state), do: {:reply, {:error, :policy_wrong_mode}, state}

  @impl true
  def handle_cast(:clock_moved_back, state) do
    if state.settings && lookup(:clock_suspect) != :saved,
      do: stop_clock(state, "The clock moved behind the policy's high-water mark")

    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick)
    {:noreply, state |> follow() |> tick()}
  end

  def handle_info(:look, state) do
    Process.send_after(self(), :look, @look)
    {:noreply, state |> follow() |> look()}
  end

  def handle_info(:seed_changed, state), do: {:noreply, follow(state)}

  def handle_info(_, state), do: {:noreply, state}

  # Opens the policy again if the seed names another host than before, or none, or one again.
  defp follow(%{settings: settings} = state) do
    if lookup(:follows_seed) == true and moved?(settings, seed_host()),
      do: open(state),
      else: state
  end

  defp moved?(_, @unavailable), do: false
  defp moved?(nil, {:ok, _}), do: lookup(:status) == {:error, :policy_host_unknown}
  defp moved?(nil, _), do: false
  defp moved?(%{target: target}, host), do: host != {:ok, target}

  # The database may have been unavailable at start.
  defp tick(%{settings: nil} = state) do
    if lookup(:status) == @unavailable, do: open(state), else: deliver_again(state)
  end

  defp tick(state) do
    for hold <- @holds, lookup(hold) == :unsaved, do: hold(state, hold)
    unless lookup(:clock_suspect), do: save_clock(state)
    deliver_again(state)
  end

  # The file is as it was, but the disk may give it now, or the database accept its document.
  defp deliver_again(%{delivered: {:refused, reason}} = state)
       when reason in [:policy_unavailable, :document_unreadable],
       do: deliver(state)

  defp deliver_again(state), do: state

  # Without a recent mark a step back would go unnoticed, so a policy with a validity
  # window stops when the mark cannot be saved.
  defp save_clock(state) do
    if timed?(state), do: advance_clock(state, clock())
  end

  defp advance_clock(%{installation: id} = state, now) do
    case write(fn -> {:ok, raise_mark(id, now)} end) do
      {:ok, {1, _}} -> :ok
      {:ok, _} -> stop_clock(state, "The clock moved behind the policy's high-water mark")
      _ -> stop_clock(state, "The policy's high-water mark cannot be saved")
    end
  end

  defp stop_clock(state, reason) do
    Logger.error(reason)
    hold(state, :clock_suspect)
  end

  # Documents that cannot be read may have a validity window.
  defp timed?(state) do
    case active_documents(state.settings, state.installation) do
      {:ok, documents} -> Enum.any?(documents, &clock_bound?/1)
      _ -> true
    end
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  defp raise_mark(id, now) do
    behind = from i in Installation, where: i.id == ^id and i.clock_high_water <= ^now
    Repo.update_all(behind, set: [clock_high_water: now])
  end

  # Only a refresh ends a hold, and a restart must not. If it cannot be saved, it stays
  # in memory and the next tick tries again.
  defp hold(%{installation: id}, hold) do
    if hold == :refresh_required, do: put(:usable, false)
    put(hold, :unsaved)
    query = from i in Installation, where: i.id == ^id

    with {:ok, _} <- write(fn -> {:ok, Repo.update_all(query, set: [{hold, 1}])} end),
         do: put(hold, :saved)

    :ok
  end

  defp resume do
    for hold <- @holds, do: :ets.delete(__MODULE__, hold)
    put(:usable, true)
    :ok
  end

  defp refreshed(id, now) do
    query = from i in Installation, where: i.id == ^id
    set = [clock_suspect: 0, refresh_required: 0, clock_high_water: now]
    Repo.update_all(query, set: set)
  end

  # Owner grants have their own path, because their author is not the provisioner.
  defp provisioned(settings, document) do
    generation = document.generation || 0

    cond do
      document.kind == :owner_grants or document.kind not in Policy.kinds(settings.mode) ->
        {:error, :policy_wrong_mode}

      document.issuer != settings.issuer ->
        {:error, :policy_wrong_issuer}

      document.target != settings.target ->
        {:error, :policy_wrong_target}

      generation != settings.generation ->
        {:error, :policy_wrong_generation}

      true ->
        :ok
    end
  end

  defp signed(%Document{kind: :central}, settings, bytes, signature),
    do: Authority.verify_policy(settings, bytes, signature)

  defp signed(_, _, _, _), do: :ok

  # The baseline decides who is an owner, so nothing about the document is looked at,
  # or answered, before that. An expired baseline or one whose expiry cannot be judged
  # designates nobody.
  defp designated(%{settings: settings, installation: id}, principal, request) do
    with {:mode, :baseline} <- {:mode, settings.mode},
         {:target, true} <-
           {:target, Map.get(request, :target, settings.target) == settings.target},
         {:ok, documents} <- active_documents(settings, id),
         %Document{} = baseline <- Enum.find(documents, &(&1.kind == :baseline)),
         :ok <- designates(id, baseline),
         {:owner, true} <- {:owner, principal in baseline.owners} do
      {:ok, baseline}
    else
      {:mode, _} -> {:error, :policy_wrong_mode}
      {:target, _} -> {:error, :policy_wrong_target}
      {:owner, _} -> {:error, :policy_not_owner}
      nil -> {:error, :policy_incomplete}
      {:error, _} = error -> error
    end
  end

  defp designates(id, baseline) do
    now = clock()

    with :ok <- usable(Repo.get!(Installation, id), [baseline], now),
         do: current_baseline(baseline, now)
  end

  defp current_baseline(baseline, now) do
    if Document.valid_at?(baseline, now), do: :ok, else: {:error, :policy_baseline_not_valid}
  end

  defp declared(document, principal, baseline) do
    cond do
      document.kind != :owner_grants -> {:error, :policy_wrong_kind}
      document.target != baseline.target -> {:error, :policy_wrong_target}
      document.issuer != principal -> {:error, :policy_wrong_issuer}
      true -> contained(Containment.excess(document, baseline))
    end
  end

  defp contained([]), do: :ok
  defp contained(excess), do: {:error, {:outside_baseline, excess}}

  # The document is sealed into the journal entry. A host without a reader key can still
  # withdraw a grant: the entry has the digest, and the revision keeps the document.
  defp declare(state, {document, bytes}, baseline, request) do
    activate = fn content ->
      declared = {state.installation, baseline, document}
      record = &journal(&1, declared, request, content)
      check = &authorized(declared, request, &1)
      install(state, document, bytes, nil, record, check)
    end

    with {:error, :reader_key_unavailable} <- Content.with_sealed(bytes, activate),
         do: activate.(nil)
  end

  defp journal(:unchanged, _, _, _), do: {:ok, nil}

  defp journal(:activated, declared, request, content) do
    declared
    |> entry(request, content)
    |> Journal.append_in_transaction(System.os_time(:millisecond))
  end

  defp authorized({id, baseline, document}, request, phase) do
    with :ok <- in_time(request, System.os_time(:millisecond)),
         :ok <- owner_check(id, baseline, phase),
         do: valid(document, clock())
  end

  # Inside one write transaction the installation cannot change. Check the
  # clocks between entries without reading it from the database for each one.
  defp owner_check(_, baseline, :between), do: current_baseline(baseline, clock())
  defp owner_check(id, baseline, :full), do: designates(id, baseline)

  defp in_time(%{deadline: deadline}, now) when now >= deadline,
    do: {:error, :assertion_expired}

  defp in_time(_, _), do: :ok

  defp entry({id, baseline, document}, request, content) do
    {:ok, policy} = Policy.compose(:baseline, id, [baseline, document])
    change = %{"event" => "owner_grants", "digest" => document.digest}
    metadata = Map.merge(Policy.evidence(policy), change)

    entry = %{
      kind: "policy",
      target: document.target,
      principal: document.issuer,
      gateway: request[:gateway],
      metadata: Map.merge(Map.get(request, :metadata, %{}), metadata)
    }

    if content, do: Map.put(entry, :content, content), else: entry
  end

  defp install(state, document, bytes, signature) do
    check = fn _ -> if document.kind == :central, do: :ok, else: valid(document, clock()) end
    install(state, document, bytes, signature, &delivered(document, &1), check)
  end

  defp install(state, document, bytes, signature, record, check) do
    now = clock()

    commit = fn change, checkpoint ->
      # The wait for the writer and the namespace entries can both take time.
      step = between(checkpoint, check)

      with {:ok, documents} <- previous(state, document.kind),
           previous = Enum.find(documents, &(&1.kind == document.kind)),
           {:ok, _} <- store(state, document, bytes, signature, change, now),
           :ok <- check.(:full),
           {:ok, activation} = recorded <- record.(change),
           :ok <- Namespaces.record(previous, document, activation, step),
           :ok <- withdraw(state, document, documents, activation, step),
           :ok <- recheck(activation, check),
           # The seed may have changed since the check before. This one is the last step.
           {:ok, _} <- located(state.settings),
           do: recorded
    end

    with :ok <- valid(document, now),
         {:ok, change} <- newer(state, document),
         :ok <- raise_evidence(state, document),
         :ok <- forget_local(document.kind),
         :ok <- save(state, &commit.(change, &1)) do
      # Only provisioning vouches for local policy, so repeating it is its refresh.
      if document.kind in [:baseline, :standalone], do: resume()
      cache_active(state)
      {:ok, change}
    end
  end

  defp between(checkpoint, check) do
    fn -> with :ok <- checkpoint.(), do: check.(:between) end
  end

  defp recheck(nil, _), do: :ok
  defp recheck(_, check), do: check.(:full)

  # A previous installation of this host is not part of this change.
  defp previous(_, :central), do: {:ok, []}
  defp previous(state, _), do: active_documents(state.settings, state.installation)

  defp withdraw(_, _, _, nil, _), do: :ok

  defp withdraw(%{settings: %{mode: :baseline}} = state, document, documents, activation, check) do
    # Check the actual grant for this operation, even when the agent remains
    # on the namespace's access list through a different operation.
    layers = [document | Enum.reject(documents, &(&1.kind == document.kind))]

    kept? =
      case Policy.compose(:baseline, state.installation, layers) do
        {:ok, policy} ->
          fn normal ->
            Policy.check_namespace(policy, normal, normal.operation, normal.namespace) == :ok
          end

        {:error, :policy_incomplete} ->
          fn _ -> false end
      end

    Normals.withdraw_unless(kept?, activation.recorded_at, check)
  end

  defp withdraw(_, _, _, _, _), do: :ok

  # A failed activation rolls its mark back too. The active policy stays only if the
  # mark can still be saved without it.
  defp save(state, fun) do
    case write(fun) do
      {:ok, _} ->
        :ok

      error ->
        save_clock(state)
        error
    end
  end

  defp valid(document, now),
    do: if(Document.valid_at?(document, now), do: :ok, else: {:error, :policy_not_valid})

  # One revision has one meaning for an issuer, target and generation, also across
  # installations.
  defp newer(state, %{revision: revision, digest: digest} = document) do
    case last_used(document) do
      nil ->
        {:ok, :activated}

      %{revision: held} when held < revision ->
        {:ok, :activated}

      %{revision: ^revision, digest: ^digest, installation_id: id} ->
        {:ok, if(id == state.installation, do: :unchanged, else: :activated)}

      %{revision: ^revision} ->
        {:error, :policy_revision_conflict}

      _ ->
        {:error, :policy_older}
    end
  end

  # All owners share one sequence of owner-grant revisions.
  defp last_used(%{kind: kind, target: target} = document) do
    generation = document.generation || 0

    used =
      from r in Revision,
        where: r.kind == ^kind and r.target == ^target and r.generation == ^generation,
        order_by: [desc: r.revision, desc: r.id],
        limit: 1

    if kind == :owner_grants,
      do: Repo.one(used),
      else: Repo.one(where(used, [r], r.issuer == ^document.issuer))
  end

  # The evidence moves first. If it stayed behind, a snapshot taken before this
  # revision would match it and bring the previous policy back. Without any
  # evidence nothing is written here: only a confirmation may create it.
  defp raise_evidence(state, %Document{kind: :central} = new) do
    %{settings: settings, installation: id} = state

    result =
      case Continuity.check(settings, id) do
        :none -> :ok
        {:ok, {held, _}} when held > new.revision -> {:error, :policy_older}
        {:ok, held} when held == {new.revision, new.digest} -> :ok
        {:ok, {held, _}} when held == new.revision -> {:error, :policy_revision_conflict}
        {:ok, _} -> Continuity.write(settings, id, new.revision, new.digest)
        error -> error
      end

    if result in [{:error, :continuity_unavailable}, {:error, :enrollment_lost}],
      do: hold(state, :refresh_required)

    result
  end

  defp raise_evidence(_, _), do: :ok

  defp store(%{installation: id}, document, bytes, signature, change, now) do
    if change == :activated do
      row = %Revision{
        installation_id: id,
        kind: document.kind,
        issuer: document.issuer,
        target: document.target,
        generation: document.generation || 0,
        revision: document.revision,
        digest: document.digest,
        expires_at: document.expires_at,
        document: bytes,
        key_id: signature && signature.key_id,
        signature: signature && Base.url_encode64(signature.signature, padding: false),
        activated_at: now
      }

      # A debug log of the query would hold the document.
      Repo.insert!(row, log: false)
    end

    cond do
      document.kind in [:baseline, :standalone] -> refreshed(id, now)
      clock_bound?(document) -> raise_mark(id, now)
      true -> :ok
    end

    {:ok, change}
  end

  defp confirmed(state, statement) do
    %{"revision" => revision, "digest" => digest, "issued_at" => issued_at} = statement

    with :ok <- answers(state.challenge, statement),
         do: refresh(state, revision, digest, issued_at)
  end

  # From here on the authority has answered. If the host cannot act on the answer, it
  # does not know that its policy is current, so every failure stops the policy.
  defp refresh(state, revision, digest, issued_at) do
    now = clock()

    with :ok <- newest(state, revision, digest),
         :ok <- agrees(state, issued_at, now),
         :ok <- confirm_evidence(state, revision, digest),
         :ok <- save_refresh(state, now),
         do: resume()
  rescue
    exception ->
      Logger.error("Policy refresh failed with #{inspect(exception.__struct__)}")
      hold(state, :refresh_required)
      @unavailable
  end

  defp agrees(state, issued_at, now) do
    if abs(now - issued_at) <= @confirmation_window_ms do
      :ok
    else
      hold(state, :clock_suspect)
      {:error, :clock_unreliable}
    end
  end

  defp save_refresh(state, now) do
    case write(fn -> {:ok, refreshed(state.installation, now)} end) do
      {:ok, _} ->
        :ok

      error ->
        hold(state, :refresh_required)
        error
    end
  end

  defp answers({challenge, deadline}, statement) do
    if Map.take(statement, Map.keys(challenge)) == challenge and
         System.monotonic_time(:millisecond) < deadline,
       do: :ok,
       else: {:error, :confirmation_mismatch}
  end

  defp answers(nil, _), do: {:error, :confirmation_mismatch}

  # An authentic answer that names another revision means this host is behind. The
  # evidence moves to a newer one at once, so that a restored disk cannot resume.
  defp newest(state, revision, digest) do
    case active_revisions(state.installation) do
      [%{revision: ^revision, digest: ^digest}] ->
        :ok

      _ ->
        hold(state, :refresh_required)
        with :ok <- supersede_evidence(state, revision, digest), do: {:error, :policy_superseded}
    end
  end

  defp supersede_evidence(%{settings: settings, installation: id}, revision, digest) do
    case Continuity.check(settings, id) do
      {:ok, {held, _}} when held >= revision -> :ok
      {:error, _} = error -> error
      _ -> Continuity.write(settings, id, revision, digest)
    end
  end

  # If the evidence cannot be brought to the confirmed revision, or is already past it,
  # the policy stops as it does when an activation cannot move the evidence.
  defp confirm_evidence(%{settings: settings, installation: id} = state, revision, digest) do
    result =
      case Continuity.check(settings, id) do
        {:ok, {held, _}} when held > revision -> {:error, :policy_older}
        {:ok, {^revision, ^digest}} -> :ok
        {:ok, {^revision, _}} -> {:error, :policy_revision_conflict}
        {:error, _} = error -> error
        _ -> Continuity.write(settings, id, revision, digest)
      end

    if result != :ok, do: hold(state, :refresh_required)
    result
  end

  # A database error refuses the call. Repeated crashes here would take core down.
  defp guarded(fun) do
    fun.()
  rescue
    exception ->
      Logger.error("Policy change failed with #{inspect(exception.__struct__)}")
      @unavailable
  end

  # A look at the file must not end this process, whatever becomes of the database.
  defp safely(fun) do
    guarded(fun)
  catch
    :exit, _ ->
      Logger.error("Policy change failed with an exit")
      @unavailable
  end

  defp write(fun) do
    with {:error, :journal_unavailable} <- Writer.run(fun), do: @unavailable
  end
end
