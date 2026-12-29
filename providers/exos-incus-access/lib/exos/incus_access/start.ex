defmodule ExOS.IncusAccess.Start do
  @moduledoc """
  The random value of this start of the machine. Every access list has to name it, so no
  list from before a restart or a restored disk counts again.

  It is in a file below `/run`, which is empty after a start of the machine and stays when
  only the program restarts.

  Only root can write there. A directory in the place of the file is nothing this program
  made, so it removes nothing and stops. A start of the machine clears it.
  """

  @doc "Reads the value, or makes it if there is none. An unusable file gets a new value."
  @spec value(Path.t()) :: String.t()
  def value(directory) do
    path = Path.join(directory, "start")

    with {:ok, value} <- File.read(path),
         true <- Regex.match?(~r/\A[0-9a-f]{32}\z/, value) do
      value
    else
      _ -> make(path)
    end
  end

  # The rename leaves the whole value or none. Nobody saw a value that was not stored.
  defp make(path) do
    value = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    File.write!(path <> ".new", value)
    File.rename!(path <> ".new", path)
    value
  end
end
