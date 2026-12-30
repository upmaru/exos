defmodule ExOS.IncusAccess.Removal do
  @moduledoc """
  Takes the certificate off the machine, for root when ExOS leaves it: first every entry of
  its own in Incus, then the files. It needs no list, because it only takes away.

  After an error the files stay, because they are the last that says which entries are its
  own. Running it again goes on.
  """
  require Logger

  alias ExOS.IncusAccess.{Control, Files, Handover, Incus, Pair, State}

  @doc """
  The options are those of `ExOS.IncusAccess.Keeper`, and `:control` is the control socket.
  While the program runs, it would make a new certificate for the list that it has.
  """
  @spec run(map()) :: :ok | {:error, atom() | {atom(), String.t()}}
  def run(%{directory: directory, runtime: runtime, owner: owner} = options) do
    done = Map.get(options, :done, fn _ -> :ok end)

    with :ok <- if(Control.served?(options.control), do: {:error, :running}, else: :ok),
         :ok <- Files.private(directory, owner),
         {:ok, found} <- Pair.directories(directory),
         record = State.record(directory, owner),
         pairs = if(record, do: Enum.map(record.pairs, &elem(&1, 0)), else: []),
         names = Enum.map(found ++ pairs, &Pair.name(&1.id)),
         :ok <- withdraw(runtime, done),
         {:ok, incus} <- Incus.connect(options.socket, done),
         {:ok, entries} <- Incus.certificates(incus),
         :ok <- delete(incus, entries, names, Enum.map(pairs, & &1.fingerprint)) do
      State.clear(directory, done)
    end
  end

  # The list too, so that the program does not go on with it if somebody starts it again.
  defp withdraw(runtime, done) do
    with :ok <- Handover.clear(runtime, done), do: Files.discard(Path.join(runtime, "list"))
  end

  defp delete(incus, entries, names, fingerprints) do
    own = Enum.filter(entries, &(&1["name"] in names or &1["fingerprint"] in fingerprints))

    Enum.reduce_while(own, :ok, fn entry, :ok ->
      case Incus.delete(incus, entry["fingerprint"]) do
        :ok ->
          Logger.info("Removed from Incus: #{entry["name"]} (#{entry["fingerprint"]})")
          {:cont, :ok}

        error ->
          {:halt, error}
      end
    end)
  end
end
