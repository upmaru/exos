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

  The file is there as `changing` before the change and then gets its name. So a program
  that was stopped in between knows that it still has to announce something. The provider may
  then restart once without a change, but it never goes on with what is gone.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.IncusAccess.Files

  @file_name "provider.json"
  @link "pair"
  @changing "changing"
  @changed "changed"

  @doc "Gives the provider this pair and address. If it has them already, nothing is written."
  @spec give(Path.t(), String.t(), String.t(), Path.t(), Files.done()) :: :ok | {:error, atom()}
  def give(runtime, url, fingerprint, pair, done) do
    file = Path.join(runtime, @file_name)
    content = CanonicalJSON.encode!(%{"url" => url, "fingerprint" => fingerprint})

    if File.read(file) == {:ok, content} and given(runtime) == pair do
      announce(runtime, done)
    else
      link = Path.join(runtime, @link)

      with :ok <- withdraw(runtime, done),
           :ok <- Files.discard(link),
           :ok <- File.ln_s(pair, link),
           done.("link the pair for the provider"),
           :ok <- prepare(runtime, done),
           :ok <- Files.replace(file, content) do
        done.("give the provider its file")
        announce(runtime, done)
      end
    end
  end

  @doc "The provider may not start any more."
  @spec withdraw(Path.t(), Files.done()) :: :ok | {:error, atom()}
  def withdraw(runtime, done) do
    file = Path.join(runtime, @file_name)

    if File.exists?(file) do
      with :ok <- prepare(runtime, done),
           :ok <- Files.discard(file) do
        done.("take the file of the provider")
        announce(runtime, done)
      end
    else
      announce(runtime, done)
    end
  end

  defp prepare(runtime, done) do
    with :ok <- File.touch(Path.join(runtime, @changing)) do
      done.("prepare the announcement")
      :ok
    end
  end

  @doc "Announces a change after which the program was stopped, if there is one."
  @spec announce(Path.t(), Files.done()) :: :ok | {:error, atom()}
  def announce(runtime, done) do
    case File.rename(Path.join(runtime, @changing), Path.join(runtime, @changed)) do
      :ok ->
        done.("announce the change")
        :ok

      {:error, :enoent} ->
        :ok

      error ->
        error
    end
  end

  @doc "Removes all of it, when ExOS leaves the machine."
  @spec clear(Path.t(), Files.done()) :: :ok | {:error, atom()}
  def clear(runtime, done) do
    with :ok <- withdraw(runtime, done), do: Files.discard(Path.join(runtime, @link))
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
