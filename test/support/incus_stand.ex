defmodule ExOS.IncusStand do
  @moduledoc """
  The packaged Incus provider and a scripted Incus, each in a BEAM of its own. So a test
  stops the provider as a crash or a reboot does.

  Both come from `providers/exos-incus`, which has to be compiled for its tests before.
  Nothing real is created. The scripted Incus counts the creates that arrive.
  """
  import ExUnit.Callbacks

  alias ExOS.ProviderFixture

  @build Path.expand("../../providers/exos-incus/_build/test/lib", __DIR__)
  @stand ExOS.Incus.Stand
  @scripted ExOS.Incus.ScriptedIncus
  @application ExOS.Incus.Application

  @doc "Starts both and enables the provider for `target` in the directory `root`."
  def start(target) do
    root = ProviderFixture.directory()
    File.chmod!(root, 0o700)
    [credentials, bundle, state] = for d <- ~w(credentials bundle state), do: mkdir(root, d)

    incus = beam()
    script = call(incus, @stand, :start, [credentials])

    env =
      Map.merge(script.env, %{
        "EXOS_PROVIDER_SOCKET" => Path.join(root, "http.sock"),
        "EXOS_PROVIDER_PEERS" => to_string(File.stat!(root).uid),
        "EXOS_PROVIDER_TARGET" => target,
        "EXOS_PROVIDER_GENERATION" => "7",
        "EXOS_PROVIDER_BUNDLE" => bundle,
        "STATE_DIRECTORY" => state
      })

    manifest = call(incus, @application, :package, [bundle])

    ProviderFixture.write(root, "exos-incus", %{
      "provider" => "exos-incus",
      "version" => manifest["version"],
      "target" => target,
      "generation" => "7",
      "label" => nil,
      "socket" => env["EXOS_PROVIDER_SOCKET"],
      "manifest" => Path.join(bundle, "manifest.json"),
      "cassette" => Path.join(bundle, "cassette.sqlite3")
    })

    start_provider(%{root: root, incus: incus, script: script, env: env, provider: nil})
  end

  defp mkdir(root, name) do
    path = Path.join(root, name)
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    path
  end

  @doc "Starts the provider again, with the state that it left on its disk."
  def start_provider(stand) do
    provider = beam()
    {:ok, _} = call(provider, Application, :ensure_all_started, [:exos_incus])
    :ok = call(provider, @stand, :start_provider, [stand.env])
    %{stand | provider: provider}
  end

  @doc "Kills the provider's operating system process, with whatever it was doing."
  def kill_provider(%{provider: provider} = stand) do
    os = call(provider, :os, :getpid, [])
    ref = Process.monitor(provider)
    {_, 0} = System.cmd("kill", ["-9", to_string(os)])

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      5_000 -> raise "the provider did not stop"
    end

    %{stand | provider: nil}
  end

  def answer(stand, mode), do: call(stand.incus, @stand, :answer, [stand.script, mode])
  def creates(stand), do: call(stand.incus, @stand, :creates, [stand.script])

  @doc "Changes the state of the scripted Incus under `path`, such as its `:instances`."
  def change(stand, path, value),
    do: call(stand.incus, @scripted, :change, [stand.script, path, value])

  def finish(stand, status), do: call(stand.incus, @stand, :finish, [stand.script, status])

  defp call(peer, module, fun, args), do: :peer.call(peer, module, fun, args, 15_000)

  # Controlled over its standard input, so it needs neither a name nor a network.
  defp beam do
    File.dir?(@build) ||
      raise "compile providers/exos-incus with MIX_ENV=test first, as mise run check does"

    elixir = :elixir |> Application.app_dir() |> Path.dirname()
    paths = Enum.flat_map([@build, elixir], &Path.wildcard(Path.join(&1, "*/ebin")))
    args = Enum.flat_map(paths, &[~c"-pa", to_charlist(&1)])

    {:ok, peer, _} =
      :peer.start(%{connection: :standard_io, args: args, wait_boot: 15_000})

    on_exit(fn -> if Process.alive?(peer), do: :peer.stop(peer) end)
    {:ok, _} = call(peer, Application, :ensure_all_started, [:logger])
    :ok = call(peer, Logger, :configure, [[level: :none]])
    peer
  end
end
