defmodule ExOS.IncusAccess.Handover do
  @moduledoc """
  What the provider gets, below `/run`: `provider.json` with the URL and the fingerprint of
  Incus, and `pair`, a link to the directory of the present pair. systemd reads both as root
  and passes them on as credentials.

  The provider may start as long as `provider.json` exists, and has to restart when it is
  written. So this file goes first and comes last.

  After each change of it there is an empty file `changed`. Whoever looks after the
  provider removes that first and then starts, restarts or stops it. So a change that
  arrives during a restart is not missed.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.IncusAccess.Files

  @file_name "provider.json"
  @link "pair"
  @changed "changed"

  @doc "Gives the provider this pair and address. If it has them already, nothing is written."
  @spec give(Path.t(), String.t(), String.t(), Path.t(), Files.done()) :: :ok | {:error, atom()}
  def give(runtime, url, fingerprint, pair, done) do
    file = Path.join(runtime, @file_name)
    content = CanonicalJSON.encode!(%{"url" => url, "fingerprint" => fingerprint})

    if File.read(file) == {:ok, content} and given(runtime) == pair do
      :ok
    else
      link = Path.join(runtime, @link)

      with :ok <- withdraw(runtime),
           done.("withdraw what the provider has"),
           :ok <- Files.discard(link),
           :ok <- File.ln_s(pair, link),
           done.("link the pair for the provider"),
           :ok <- Files.replace(file, content),
           :ok <- changed(runtime) do
        done.("give the provider its file")
        :ok
      end
    end
  end

  @doc "The provider may not start any more."
  @spec withdraw(Path.t()) :: :ok | {:error, atom()}
  def withdraw(runtime) do
    case File.rm(Path.join(runtime, @file_name)) do
      :ok -> changed(runtime)
      {:error, :enoent} -> :ok
      error -> error
    end
  end

  defp changed(runtime), do: File.touch(Path.join(runtime, @changed))

  @doc "Removes all of it, when ExOS leaves the machine."
  @spec clear(Path.t()) :: :ok | {:error, atom()}
  def clear(runtime) do
    with :ok <- withdraw(runtime), do: Files.discard(Path.join(runtime, @link))
  end

  @doc "The directory of the pair that the provider gets, or nil."
  @spec given(Path.t()) :: Path.t() | nil
  def given(runtime) do
    case File.read_link(Path.join(runtime, @link)) do
      {:ok, pair} -> pair
      _ -> nil
    end
  end
end
