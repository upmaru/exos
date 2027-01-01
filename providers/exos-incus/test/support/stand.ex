defmodule ExOS.Incus.Stand do
  @moduledoc """
  A scripted Incus for the tests of ExOS core, which run in another BEAM and call these
  functions remotely. The provider runs in a third one, as its release does.
  """
  alias ExOS.Incus.Application, as: Provider
  alias ExOS.Incus.ScriptedIncus, as: Incus
  alias ExOS.ProviderKit.Server

  @doc "Starts it. `directory` gets the provider's credentials. Returns its state."
  def start(directory) do
    {:ok, _} = Application.ensure_all_started(:plug_cowboy)
    incus = Incus.start(%{}, directory, &start_child/1)
    Incus.change(incus, [:mode], :accept)
    Incus.change(incus, [:create], fn _ -> create(incus) end)
    Incus.change(incus, [:operations, Incus.operation()], :running)
    incus
  end

  @doc "Starts the provider in this BEAM, from the environment that its release would have."
  def start_provider(env) do
    start_child({Server, Provider.options(env)})
    :ok
  end

  # Nothing here outlives the BEAM, whose own supervisor can keep it.
  defp start_child(spec) do
    spec = Supervisor.child_spec(spec, restart: :temporary)
    {:ok, _} = :supervisor.start_child(:kernel_safe_sup, spec)
  end

  @doc """
  What the next creates come to: `:accept`, `:refuse`, `:hang_up` after the create arrived,
  or `:hold` until this is called again.
  """
  def answer(incus, mode), do: Incus.change(incus, [:mode], mode)

  @doc "How many creates arrived, whatever the answer."
  def creates(incus), do: length(Incus.writes(incus))

  @doc "Ends the operation of the create."
  def finish(incus, status), do: Incus.change(incus, [:operations, Incus.operation()], status)

  defp create(%{agent: agent} = incus) do
    case Agent.get(agent, & &1.mode) do
      :accept ->
        Incus.accepted()

      :refuse ->
        Incus.refusal(400)

      :hang_up ->
        :hang_up

      :hold ->
        Process.sleep(10)
        create(incus)
    end
  end
end
