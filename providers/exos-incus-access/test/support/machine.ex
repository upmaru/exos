defmodule ExOS.IncusAccess.Machine do
  @moduledoc """
  A machine for tests: a scripted Incus that other people use too, a seed, a state directory
  and one below `/run`. The program can be started and stopped on it.
  """
  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias ExOS.IncusAccess.{Disk, Keeper, Lists, Record, ScriptedIncus}

  # A pass starts only when a test says so.
  @never 3_600_000

  @doc "Makes one. Unix sockets need a short path, so it is not in the directory of the test."
  def new do
    root = Path.join(System.tmp_dir!(), "eia-" <> Base.encode16(:crypto.strong_rand_bytes(5)))
    [directory, runtime] = for name <- ~w(state run), do: Path.join(root, name)

    for path <- [root, directory, runtime] do
      File.mkdir!(path)
      File.chmod!(path, 0o700)
    end

    on_exit(fn -> File.rm_rf!(root) end)
    incus = ScriptedIncus.start(root)
    on_exit(fn -> :cowboy.stop_listener(incus.ref) end)
    port = ScriptedIncus.serve(incus.tls)
    ScriptedIncus.change(incus, &%{&1 | address: "127.0.0.1:#{port}"})
    {private, key} = Lists.key("k1")

    machine = %{
      incus: incus,
      private: private,
      options: %{
        directory: directory,
        runtime: runtime,
        control: Path.join(runtime, "control.sock"),
        owner: File.stat!(directory).uid,
        socket: incus.socket,
        url: "https://127.0.0.1:#{port}",
        seed: Path.join(root, "seed.json"),
        gateway: "macus",
        now: &Lists.now/0,
        every: @never,
        retry: @never,
        answer: @never
      }
    }

    seed(machine, [{"macus", [key]}])
    Map.put(machine, :others, others(incus))
  end

  @doc "Writes the seed with these gateways and keys."
  def seed(machine, gateways) do
    gateways =
      for {id, keys} <- gateways do
        keys =
          for key <- keys do
            public = Base.url_encode64(key.public_key, padding: false)
            %{"key_id" => key.key_id, "public_key" => public}
          end

        %{"id" => id, "keys" => keys}
      end

    seed = %{version: 1, host_id: "exos-vz-1", domain: "macus.internal", gateways: gateways}
    File.write!(machine.options.seed, JSON.encode!(seed))
  end

  # What other people have in this Incus, with everything that could be mistaken for ExOS.
  defp others(incus) do
    id = String.duplicate("a", 32)

    for entry <- [
          %{"name" => "somebody"},
          %{"name" => "restricted", "restricted" => true, "projects" => ["agents"]},
          %{"name" => "node", "type" => "server"},
          %{"name" => "copy", "restricted" => true, "description" => "ExOS"},
          %{"name" => "exos-incus", "restricted" => true, "projects" => ["agents"]},
          %{"name" => "exos-incus:" <> id, "restricted" => true, "projects" => ["agents"]}
        ],
        do: ScriptedIncus.add(incus, entry)

    ScriptedIncus.get(incus).certificates
  end

  @doc "One more entry of others, whose name only starts or ends like that of ExOS."
  def similar(machine) do
    name = own(machine)["name"]

    for name <- [name <> "0", String.slice(name, 0..-2//1), " " <> name, String.upcase(name)],
        do: ScriptedIncus.add(machine.incus, %{"name" => name, "restricted" => true})

    others = Enum.reject(ScriptedIncus.get(machine.incus).certificates, &(&1["name"] == name))
    %{machine | others: others}
  end

  @doc "Starts the program and waits for its first pass."
  def start(machine, changes \\ %{}) do
    options = machine.options |> Map.delete(:control) |> Map.merge(changes) |> Map.to_list()
    pid = start_supervised!({Keeper, options}, id: Keeper, restart: :temporary)
    machine = Map.put(machine, :keeper, pid)
    idle(machine)
    machine
  end

  def stop(machine) do
    # A program that was killed is gone already.
    _ = stop_supervised(Keeper)
    machine
  end

  @doc "Starts the program again. `:machine` also empties what is below `/run`."
  def restart(machine, what \\ :program, changes \\ %{}) do
    stop(machine)
    if what == :machine, do: empty(machine.options.runtime)
    start(machine, changes)
  end

  defp empty(directory),
    do: for(name <- File.ls!(directory), do: File.rm_rf!(Path.join(directory, name)))

  @doc """
  Runs `fun` and kills the whole program right after its operation number `count`, on the
  disk or in Incus. Returns the names of the operations until then. Without a stop it lets
  `fun` end.
  """
  def interrupted(machine, count, fun) do
    {:ok, names} = Agent.start_link(fn -> [] end)
    armed = :atomics.new(1, [])
    test = self()

    done = fn name ->
      # The pass is a process of its own, which the keeper started.
      keeper = List.last(Process.get(:"$callers", [self()]))

      if :atomics.get(armed, 1) == 1 and
           Agent.get_and_update(names, &{length(&1) + 1, [name | &1]}) == count do
        send(test, :interrupted)
        Process.exit(keeper, :kill)
        Process.exit(self(), :kill)
      end
    end

    machine = start(machine, %{done: done})
    :atomics.put(armed, 1, 1)
    monitor = Process.monitor(machine.keeper)
    {pid, caller} = spawn_monitor(fn -> fun.(machine) end)
    receive do: ({:DOWN, ^caller, :process, ^pid, _} -> :ok)
    others!(machine)

    receive do
      :interrupted -> receive do: ({:DOWN, ^monitor, :process, _, _} -> :ok)
    after
      0 -> :ok
    end

    :atomics.put(armed, 1, 0)
    stop(machine)

    # Without the fingerprint, which is another one each time.
    for name <- Agent.get(names, &Enum.reverse/1),
        do: String.replace(name, ~r/[0-9a-f]{64}/, "ID")
  end

  @doc "Everything that a stop could change: the disk, `/run` and Incus."
  def save(machine) do
    for name <- [:directory, :runtime],
        do: Disk.copy(machine.options[name], machine.options[name] <> ".saved")

    ScriptedIncus.get(machine.incus)
  end

  def restore(machine, incus) do
    for name <- [:directory, :runtime],
        do: Disk.copy(machine.options[name] <> ".saved", machine.options[name])

    ScriptedIncus.change(machine.incus, fn _ -> incus end)
  end

  @doc "Lets the program compare Incus with its list, as it does once a minute."
  def compare(machine) do
    send(machine.keeper, :compare)
    idle(machine)
    status(machine)
  end

  # Between two passes that belong together the process does not take another message.
  defp idle(machine) do
    if :sys.get_state(machine.keeper).pass do
      Process.sleep(1)
      idle(machine)
    else
      others!(machine)
    end
  end

  @doc "Signs a list with these changes for this start of the machine."
  def signed(machine, changes \\ %{}) do
    start = Keeper.status(machine.keeper).start
    Lists.signed(machine.private, Map.merge(%{"start" => start}, changes))
  end

  @doc "Hands over a list with these changes and returns the answer."
  def put(machine, changes \\ %{}) do
    result = Keeper.put(machine.keeper, signed(machine, changes))
    others!(machine)
    result
  end

  def status(machine), do: Keeper.status(machine.keeper)

  @doc "The entries of others are the same as at first."
  def others!(machine) do
    theirs = for %{"fingerprint" => fingerprint} <- machine.others, do: fingerprint

    assert Enum.filter(
             ScriptedIncus.get(machine.incus).certificates,
             &(&1["fingerprint"] in theirs)
           ) ==
             machine.others
  end

  @doc "All entries that are not of others."
  def entries(machine), do: ScriptedIncus.get(machine.incus).certificates -- machine.others

  @doc "The one entry that is not of others, or nil."
  def own(machine) do
    case entries(machine) do
      [] -> nil
      [entry] -> entry
    end
  end

  def record(machine) do
    {:ok, record} = Record.load(machine.options.directory, machine.options.owner)
    record
  end

  @doc "What the provider gets, or nil if it may not start."
  def handover(machine) do
    runtime = machine.options.runtime

    case File.read(Path.join(runtime, "provider.json")) do
      {:ok, text} ->
        certificate = File.read!(Path.join([runtime, "pair", "client.crt"]))
        [{_, der, _}] = :public_key.pem_decode(certificate)
        assert File.exists?(Path.join([runtime, "pair", "client.key"]))
        Map.put(JSON.decode!(text), "client", ScriptedIncus.fingerprint(der))

      _ ->
        nil
    end
  end
end
