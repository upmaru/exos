defmodule ExOS.Journal.Spool do
  @moduledoc """
  Sealed output on disk, outside SQLite, until the journal has it.

  Each attempt has a private directory with an `attempt.json` and one file per chunk
  plus one for the end. All of them are written in full when the space is reserved, so
  storing a record later needs no new space. A filesystem that copies on write cannot
  give that guarantee.

  A record overwrites its slot, is flushed, and is then renamed to its final name. A
  record that has that name is therefore complete. Its digest covers every field.
  Chunks are sealed to the reader key before they get here, and nothing here can open
  them.
  """

  alias ExOS.{CanonicalJSON, StateDirectory, UUIDv7}

  @chunk_bytes 65_536
  @slot_bytes 98_304
  @max_chunks 1_024
  @source ~r/\A[A-Za-z0-9._:\/-]{1,256}\z/
  @fields ~w(attempt_id chunks execution_id producer source step_id version)

  @enforce_keys [:id, :execution_id, :step_id, :producer, :source, :chunks]
  defstruct @enforce_keys

  @type attempt :: %__MODULE__{}
  @type entry :: map()

  def chunk_bytes, do: @chunk_bytes

  @doc "Creates the private spool directory. Without one configured there is no spool."
  @spec prepare() :: :ok | {:error, term()}
  def prepare do
    case root() do
      nil -> :ok
      directory -> StateDirectory.prepare_private(directory)
    end
  end

  @doc "Reserves space for `chunks` chunks and an end record."
  @spec reserve(attempt()) :: :ok | {:error, :spool_unavailable}
  def reserve(%__MODULE__{chunks: chunks} = attempt) when chunks in 1..@max_chunks do
    if root(), do: create(attempt), else: {:error, :spool_unavailable}
  end

  def reserve(_), do: {:error, :spool_unavailable}

  defp create(%{chunks: chunks} = attempt) do
    staging = Path.join(root(), "new-" <> attempt.id)

    with true <- Regex.match?(@source, attempt.source),
         :ok <- File.mkdir(staging),
         :ok <- File.chmod(staging, 0o700),
         :ok <- write(Path.join(staging, "attempt.json"), document(attempt)),
         :ok <- slots(staging, chunks + 1),
         :ok <- sync(staging),
         :ok <- File.rename(staging, directory(attempt)),
         :ok <- sync(root()) do
      :ok
    else
      _ ->
        File.rm_rf(staging)
        {:error, :spool_unavailable}
    end
  end

  @doc """
  Every reserved attempt, and the names of directories that do not describe one.
  Leftovers of an interrupted reservation hold no output and are removed.
  """
  @spec attempts() :: {:ok, [attempt()], [String.t()]} | {:error, term()}
  def attempts do
    with directory when is_binary(directory) <- root(),
         {:ok, names} <- File.ls(directory) do
      {staged, names} = Enum.split_with(names, &String.starts_with?(&1, "new-"))
      Enum.each(staged, &File.rm_rf(Path.join(directory, &1)))
      found = for name <- Enum.sort(names), name != "conflicts", do: {name, load(name)}

      {:ok, for({_, %__MODULE__{} = attempt} <- found, do: attempt),
       for({name, nil} <- found, do: name)}
    else
      nil -> {:ok, [], []}
      error -> error
    end
  end

  @doc "Stores one record durably. A record that is already there stays as it is."
  @spec put(attempt(), pos_integer(), map()) :: :ok | {:error, :spool_unavailable}
  def put(attempt, ordinal, fields) do
    directory = directory(attempt)
    slot = Path.join(directory, "slot-" <> name(ordinal))
    record = Path.join(directory, name(ordinal))
    bytes = attempt |> stamp(ordinal, fields) |> CanonicalJSON.encode!()

    with true <- byte_size(bytes) < @slot_bytes,
         :ok <- if(File.exists?(record), do: :ok, else: store(slot, record, bytes)),
         :ok <- sync(directory) do
      :ok
    else
      _ -> {:error, :spool_unavailable}
    end
  end

  defp store(slot, record, bytes) do
    with :ok <- overwrite(slot, [bytes, ?\n]), do: File.rename(slot, record)
  end

  @doc "Reads one record and checks its digest and that it belongs where it was found."
  @spec fetch(attempt(), pos_integer()) :: {:ok, entry()} | :missing | :corrupt
  def fetch(attempt, ordinal) do
    with {:ok, bytes} <- File.read(Path.join(directory(attempt), name(ordinal))),
         [json, _] <- :binary.split(bytes, "\n"),
         {:ok, %{"sha256" => digest} = record} <- Jason.decode(json),
         fields = Map.delete(record, "sha256"),
         true <- digest == digest(fields),
         true <-
           Map.take(fields, Map.keys(identity(attempt, ordinal))) == identity(attempt, ordinal) do
      {:ok, record}
    else
      {:error, :enoent} -> :missing
      _ -> :corrupt
    end
  end

  @doc "The ordinals that have a record, in order."
  @spec ordinals(attempt()) :: [pos_integer()]
  def ordinals(attempt) do
    for name <- Enum.sort(File.ls!(directory(attempt))),
        Regex.match?(~r/\A\d{6}\.json\z/, name),
        do: name |> String.slice(0, 6) |> String.to_integer()
  end

  @doc "Removes one record that the journal has."
  def delete(attempt, ordinal), do: File.rm(Path.join(directory(attempt), name(ordinal)))

  @doc "Removes an attempt that is finished or never started."
  def remove(attempt) do
    File.rm_rf(directory(attempt))
    sync(root())
  end

  @doc """
  Moves an attempt with unusable records aside, where nothing reads or removes it.
  Its unused space is returned.
  """
  @spec set_aside(String.t()) :: :ok | {:error, term()}
  def set_aside(name) do
    conflicts = Path.join(root(), "conflicts")
    for slot <- Path.wildcard(Path.join([root(), name, "slot-*"])), do: File.rm(slot)

    with :ok <- StateDirectory.prepare_private(conflicts),
         :ok <- File.rename(Path.join(root(), name), Path.join(conflicts, name)),
         :ok <- sync(conflicts),
         do: sync(root())
  end

  defp root, do: Application.get_env(:exos, __MODULE__, [])[:directory]
  defp directory(attempt), do: Path.join(root(), attempt.id)
  defp name(ordinal), do: String.pad_leading(to_string(ordinal), 6, "0") <> ".json"

  defp document(attempt) do
    CanonicalJSON.encode!(%{
      "version" => "exos-spool/1",
      "attempt_id" => attempt.id,
      "execution_id" => attempt.execution_id,
      "step_id" => attempt.step_id,
      "producer" => attempt.producer,
      "source" => attempt.source,
      "chunks" => attempt.chunks
    })
  end

  defp load(name) do
    with {:ok, ^name} <- UUIDv7.cast(name),
         {:ok, bytes} <- File.read(Path.join([root(), name, "attempt.json"])),
         {:ok, %{"version" => "exos-spool/1", "attempt_id" => ^name} = m} <- Jason.decode(bytes),
         true <- Enum.sort(Map.keys(m)) == @fields and m["chunks"] in 1..@max_chunks do
      %__MODULE__{
        id: name,
        execution_id: m["execution_id"],
        step_id: m["step_id"],
        producer: m["producer"],
        source: m["source"],
        chunks: m["chunks"]
      }
    else
      _ -> nil
    end
  end

  defp identity(attempt, ordinal) do
    %{
      "execution_id" => attempt.execution_id,
      "step_id" => attempt.step_id,
      "attempt_id" => attempt.id,
      "ordinal" => ordinal
    }
  end

  defp stamp(attempt, ordinal, fields) do
    record = Map.merge(fields, identity(attempt, ordinal))
    Map.put(record, "sha256", digest(record))
  end

  defp digest(fields) do
    :crypto.hash(:sha256, ["exos-spool/1", 0, CanonicalJSON.encode!(fields)])
    |> Base.encode16(case: :lower)
  end

  defp slots(directory, count) do
    empty = :binary.copy(<<0>>, @slot_bytes)

    Enum.reduce_while(1..count, :ok, fn ordinal, :ok ->
      case write(Path.join(directory, "slot-" <> name(ordinal)), empty) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp write(path, bytes), do: flushed(path, [:write, :exclusive], bytes)
  # Opening for reading as well keeps the reserved length.
  defp overwrite(path, bytes), do: flushed(path, [:read, :write], bytes)

  defp flushed(path, modes, bytes) do
    with {:ok, file} <- :file.open(path, [:raw, :binary | modes]) do
      try do
        with :ok <- :file.pwrite(file, 0, bytes), do: :file.sync(file)
      after
        :file.close(file)
      end
    end
  end

  # A new or renamed name is durable only once its directory is flushed.
  defp sync(directory) do
    with {:ok, file} <- :file.open(directory, [:raw, :read, :directory]) do
      try do
        :file.sync(file)
      after
        :file.close(file)
      end
    end
  end
end
