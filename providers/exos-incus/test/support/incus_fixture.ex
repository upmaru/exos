defmodule ExOS.Incus.Fixture do
  @moduledoc "The whole provider in front of a scripted Incus, called as ExOS calls it."
  import ExOS.Kit.Fixture, only: [envelope: 0, envelope: 1, request: 5, uid: 0]
  alias ExOS.Incus.Application, as: Provider
  alias ExOS.Kit.{Fixture, Receipts, Server}

  @receipt Receipts.id("exec-1", "step-1")

  @doc "Starts the provider as its release does, from the environment."
  def provider(incus, opts \\ []) do
    directory = Keyword.get_lazy(opts, :directory, &Fixture.directory/0)
    bundle = Fixture.directory()
    Provider.package(bundle)

    env =
      Map.merge(incus.env, %{
        "EXOS_PROVIDER_SOCKET" => Path.join(directory, "http.sock"),
        "EXOS_PROVIDER_PEERS" => "#{uid()}",
        "EXOS_PROVIDER_TARGET" => "host-1",
        "EXOS_PROVIDER_GENERATION" => "7",
        "EXOS_PROVIDER_BUNDLE" => bundle,
        "STATE_DIRECTORY" => directory
      })

    name = Module.concat(ExOS.Incus.Test, "P#{System.unique_integer([:positive])}")
    options = [name: name] ++ Provider.options(Map.merge(env, Keyword.get(opts, :env, %{})))
    ExUnit.Callbacks.start_supervised!({Server, options}, id: name)
    %{socket: options[:socket], name: name, directory: directory}
  end

  @doc "Stops the provider and starts it again, with its state unless told otherwise."
  def restart(provider, incus, directory \\ nil) do
    :ok = ExUnit.Callbacks.stop_supervised(provider.name)
    provider(incus, directory: directory || provider.directory)
  end

  @doc "The create that the tests plan."
  def input(changes \\ %{}) do
    Map.merge(
      %{
        "project" => "agents",
        "name" => "web",
        "image" => %{"alias" => "web"},
        "config" => %{"limits.cpu" => "2"},
        "start" => true
      },
      changes
    )
  end

  def plan(provider, input \\ input(), overrides \\ %{}) do
    body = bound() |> Map.put("input", input) |> Map.merge(overrides)
    request(provider.socket, "POST", "/provider/plans", envelope(), body)
  end

  @doc "Reads as ExOS does. The operation is named without `incus_instance_`."
  def read(provider, operation, input, overrides \\ %{}) do
    body =
      bound()
      |> Map.merge(%{"operation_id" => "incus_instance_" <> operation, "input" => input})
      |> Map.merge(overrides)

    request(provider.socket, "POST", "/provider/reads", envelope(), body)
  end

  @doc "Asks what the projects use, as ExOS does, with `time` milliseconds until the deadline."
  def usage(provider, overrides \\ %{}, time \\ 5_000) do
    body = Map.merge(bound(), overrides)
    request(provider.socket, "POST", "/provider/usage", envelope(deadline(time)), body)
  end

  @doc "Plans, and returns what ExOS submits once it has admitted the plan."
  def admitted(provider, input \\ input(), overrides \\ %{}) do
    {200, _, plan} = plan(provider, input)

    submission =
      Map.merge(bound(), %{
        "execution_id" => "exec-1",
        "step_id" => "step-1",
        "guard" => plan["guard"],
        "plan" => plan["plan"],
        "policy" => "policy-1",
        "restricted" => []
      })

    {Map.merge(submission, overrides), plan["digest"]}
  end

  @doc "Submits, with `time` milliseconds until the deadline."
  def submit(provider, {submission, digest}, time \\ 5_000) do
    headers = envelope([{"exos-plan-digest", digest} | deadline(time)])
    request(provider.socket, "POST", "/provider/submissions", headers, submission)
  end

  def receipt(provider, time \\ 5_000) do
    headers = envelope(deadline(time))
    request(provider.socket, "GET", "/provider/receipts/#{@receipt}", headers, nil)
  end

  @doc "The receipt on the provider's disk. Unlike `receipt/2`, this does not ask Incus."
  def stored(provider) do
    {:ok, receipt} = provider.name |> Module.concat(Receipts) |> Receipts.fetch(@receipt)
    receipt
  end

  @doc "Waits until `done?` returns true."
  def eventually(done?, tries \\ 1_000) do
    cond do
      done?.() ->
        :ok

      tries == 0 ->
        ExUnit.Assertions.flunk("it did not happen")

      true ->
        Process.sleep(10)
        eventually(done?, tries - 1)
    end
  end

  defp deadline(time), do: [{"exos-deadline", "#{System.system_time(:millisecond) + time}"}]

  defp bound do
    %{
      "provider" => "exos-incus",
      "target" => "host-1",
      "generation" => "7",
      "operation_id" => "incus_instance_create",
      "contract_version" => "1"
    }
  end
end
