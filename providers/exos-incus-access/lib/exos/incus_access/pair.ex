defmodule ExOS.IncusAccess.Pair do
  @moduledoc """
  One certificate and its key, in a directory whose name has its generation and ID. So a
  damaged record does not hide which pair it is.

  The key is only in its own file. No function returns it.
  """

  alias ExOS.IncusAccess.{Certificate, Files}

  @certificate "client.crt"
  @key "client.key"
  @directory ~r/\Apair-([1-9][0-9]{0,15})-([0-9a-f]{32})\z/

  @enforce_keys [:id, :generation, :fingerprint]
  defstruct @enforce_keys

  @type t :: %__MODULE__{id: String.t(), generation: pos_integer(), fingerprint: String.t()}

  @doc "The name of its entry in Incus."
  @spec name(t() | String.t()) :: String.t()
  def name(%__MODULE__{id: id}), do: name(id)
  def name(id), do: "exos-incus:" <> id

  @doc "The directory of a pair below the state directory."
  @spec directory(%{id: String.t(), generation: pos_integer()}) :: String.t()
  def directory(%{id: id, generation: generation}), do: "pair-#{generation}-#{id}"

  @doc "The IDs and generations that the directories of pairs name."
  @spec directories(Path.t()) ::
          {:ok, [%{id: String.t(), generation: pos_integer()}]} | {:error, atom()}
  def directories(state) do
    with {:ok, names} <- File.ls(state) do
      found =
        for name <- Enum.sort(names), [_, n, id] <- [Regex.run(@directory, name)], do: {n, id}

      {:ok, for({n, id} <- found, do: %{id: id, generation: String.to_integer(n)})}
    end
  end

  @doc """
  Makes a pair with a new ID, reads it back and tests it. When this returns, it is on the
  disk. Nothing uses it before the record names it.
  """
  @spec make(Path.t(), pos_integer(), Files.owner(), integer(), Files.done()) ::
          {:ok, t()} | {:error, atom()}
  def make(state, generation, owner, now, done) do
    id = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    directory = Path.join(state, directory(%{id: id, generation: generation}))

    with {:ok, pems} <- generate(id, now),
         :ok <- Files.create_directory(directory, done),
         :ok <- Files.create(Path.join(directory, @key), 0o400, pems.key, done),
         :ok <- Files.create(Path.join(directory, @certificate), 0o400, pems.certificate, done),
         {:ok, facts} <- facts(directory, owner),
         done.("test the pair"),
         :ok <- Files.flush(directory),
         done.("flush the directory of the pair"),
         :ok <- Files.flush(state) do
      done.("flush the state directory")
      {:ok, %__MODULE__{id: id, generation: generation, fingerprint: facts.fingerprint}}
    end
  end

  @doc "Whether its files are whole, belong to it and are valid at `now`."
  @spec check(t(), Path.t(), Files.owner(), integer()) ::
          {:ok, %{not_after: integer()}} | {:error, :state_damaged | :not_valid}
  def check(%__MODULE__{fingerprint: fingerprint} = pair, state, owner, now) do
    case facts(Path.join(state, directory(pair)), owner) do
      {:ok, %{fingerprint: ^fingerprint} = facts}
      when now >= facts.not_before and now < facts.not_after ->
        {:ok, %{not_after: facts.not_after}}

      {:ok, %{fingerprint: ^fingerprint}} ->
        {:error, :not_valid}

      _ ->
        {:error, :state_damaged}
    end
  end

  @doc "The end of its certificate, also after it, or nil if its files are damaged."
  @spec not_after(t(), Path.t(), Files.owner()) :: integer() | nil
  def not_after(%__MODULE__{fingerprint: fingerprint} = pair, state, owner) do
    case facts(Path.join(state, directory(pair)), owner) do
      {:ok, %{fingerprint: ^fingerprint, not_after: not_after}} -> not_after
      _ -> nil
    end
  end

  @doc "Its certificate as Incus wants it: base64 of the DER form. The key stays where it is."
  @spec certificate(t(), Path.t(), Files.owner()) :: {:ok, String.t()} | {:error, atom()}
  def certificate(pair, state, owner) do
    path = Path.join([state, directory(pair), @certificate])

    with {:ok, pem} <- Files.read(path, 0o400, owner) do
      [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)
      {:ok, Base.encode64(der)}
    end
  end

  @doc "Removes the directory of a pair. It may be gone already."
  @spec remove(%{id: String.t(), generation: pos_integer()}, Path.t()) :: :ok | {:error, atom()}
  def remove(pair, state) do
    case File.rm_rf(Path.join(state, directory(pair))) do
      {:ok, _} -> Files.flush(state)
      {:error, reason, _} -> {:error, reason}
    end
  end

  defp generate(id, now) do
    with :error <- Certificate.make(name(id), now), do: {:error, :no_certificate}
  end

  defp facts(directory, owner) do
    with :ok <- Files.private(directory, owner),
         {:ok, certificate} <- Files.read(Path.join(directory, @certificate), 0o400, owner),
         {:ok, key} <- Files.read(Path.join(directory, @key), 0o400, owner),
         :error <- Certificate.check(certificate, key),
         do: {:error, :unusable}
  end
end
