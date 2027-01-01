defmodule ExOS.ProviderKit.Drain do
  @moduledoc """
  Ends the routed requests and upgraded connections that are open when the provider stops, so
  that each has an outcome or a closing before the provider exits.

  In `ExOS.ProviderKit.Server` it comes after the listener and the store of the outcomes, so it
  stops while both still run. It has 5 seconds. What is not stored by then is missing, as
  after a crash.
  """
  use GenServer

  @wait_ms 4_500

  def start_link(opts), do: GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :open))

  @impl true
  def init(open) do
    Process.flag(:trap_exit, true)
    :ok = Registry.put_meta(open, :stopping, false)
    {:ok, open}
  end

  @impl true
  def terminate(_, open) do
    :ok = Registry.put_meta(open, :stopping, true)

    waiting =
      for {pid, id} <- Registry.lookup(open, :open), into: MapSet.new() do
        ref = Process.monitor(pid)
        send(pid, {{pid, id}, :exos_stop})
        ref
      end

    wait(waiting, System.monotonic_time(:millisecond) + @wait_ms)
  end

  # A connection ends once its outcome is reported.
  defp wait(waiting, until) do
    if MapSet.size(waiting) > 0 do
      receive do
        {:DOWN, ref, :process, _, _} -> waiting |> MapSet.delete(ref) |> wait(until)
      after
        max(until - System.monotonic_time(:millisecond), 0) -> :ok
      end
    end
  end
end
