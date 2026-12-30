defmodule ExOS.IncusAccess.Record do
  @moduledoc """
  `record.json`: the highest access list so far, and the pairs with their states. Only this
  module writes it, and only `move/3` changes a state.

  | Move | From | To | When |
  | --- | --- | --- | --- |
  | `make` | none | `made` | The files of a new pair are complete |
  | `accept` | `made` | `accepted` | Incus has its entry |
  | `replace` | `made`, `accepted` | `replaced` | Together with the `make` of a pair with a higher generation, and never alone |
  | `forget` | `replaced` | none | Its entry and its files are gone |

  So there is at most one pair that is `made` or `accepted`. It is the present one. The
  record tells a pair that Incus never had from one whose entry somebody removed, which
  nobody could see in Incus.

  Every change writes a new file, flushes it and renames it. After an error the old or the
  new record is on the disk, so the caller has to load it again.

  This is the one record of ExOS that changes its state without Eventful. Eventful needs a
  database, and core's transitions need its journal. This program has neither and never
  calls core.
  """

  require Logger

  alias ExOS.CanonicalJSON
  alias ExOS.IncusAccess.{AccessList, Files, Pair}

  @format "exos-incus-access-record/1"
  @file_name "record.json"
  @draft "record.json.new"
  @hex64 ~r/\A[0-9a-f]{64}\z/
  @id ~r/\A[0-9a-f]{32}\z/

  @moves [
    {:make, nil, "made"},
    {:accept, "made", "accepted"},
    {:replace, "made", "replaced"},
    {:replace, "accepted", "replaced"},
    {:forget, "replaced", nil}
  ]
  @present ~w(made accepted)
  @states ~w(made accepted replaced)

  @enforce_keys [:directory, :owner]
  defstruct [:directory, :owner, :seen, pairs: []]

  @type state :: String.t()
  @type t :: %__MODULE__{
          directory: Path.t(),
          owner: Files.owner(),
          seen: AccessList.seen() | nil,
          pairs: [{Pair.t(), state()}]
        }
  @type failure :: {:error, {:not_written, atom()}}

  @doc "Every allowed move, with the state before and after it. Nil is a pair that is not in the record."
  def moves, do: @moves

  @doc "The record of a state directory that has none yet. Nothing is written."
  @spec new(Path.t(), Files.owner()) :: t()
  def new(directory, owner), do: %__MODULE__{directory: directory, owner: owner}

  @doc "Reads the record and changes nothing."
  @spec load(Path.t(), Files.owner()) :: {:ok, t()} | {:error, :none | :state_damaged}
  def load(directory, owner) do
    with {:ok, bytes} <- Files.read(Path.join(directory, @file_name), 0o600, owner),
         {:ok, document} <- CanonicalJSON.decode_canonical(bytes),
         {:ok, seen, pairs} <- parse(document) do
      {:ok, %{new(directory, owner) | seen: seen, pairs: pairs}}
    else
      {:error, :enoent} -> {:error, :none}
      _ -> {:error, :state_damaged}
    end
  end

  @doc "The present pair with its state, or nil."
  @spec present(t()) :: {Pair.t(), state()} | nil
  def present(%__MODULE__{pairs: pairs}),
    do: Enum.find(pairs, fn {_, state} -> state in @present end)

  @doc "Keeps the numbers of an accepted list. The same list again writes nothing."
  @spec see(t(), AccessList.t(), Files.done()) :: {:ok, t()} | failure()
  def see(record, list, done \\ fn _ -> :ok end) do
    case AccessList.seen(list) do
      seen when seen == record.seen -> {:ok, record}
      seen -> write(%{record | seen: seen}, done)
    end
  end

  @doc """
  Makes one move of the table and logs it with the generation and fingerprint. A new pair has
  to have the generation of the highest list, and a higher one than the present pair, which
  it replaces in the same write.

  Any other move is refused, and the file stays as it is.
  """
  @spec move(t(), atom(), Pair.t(), Files.done()) ::
          {:ok, t()} | {:error, :invalid_move} | failure()
  def move(record, name, %Pair{} = pair, done \\ fn _ -> :ok end) do
    with {:ok, changes} <- changes(record, name, pair),
         pairs = Enum.reduce(changes, record.pairs, &apply_change/2),
         {:ok, record} <- write(%{record | pairs: pairs}, done) do
      for {name, pair, _} <- changes, do: log(name, pair)
      {:ok, record}
    end
  end

  @doc "Removes the file, whatever is in its place. Only for a state that starts over or ends."
  @spec remove(Path.t()) :: :ok | {:error, atom()}
  def remove(directory) do
    Enum.reduce_while([@draft, @file_name], :ok, fn name, :ok ->
      case File.rm_rf(Path.join(directory, name)) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason, _} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp changes(_, :replace, _), do: {:error, :invalid_move}

  defp changes(record, name, pair) do
    # Another pair with the same ID is not in the record either, so its move is refused.
    from = Enum.find_value(record.pairs, fn {known, state} -> known.id == pair.id && state end)
    known? = from == nil or {pair, from} in record.pairs

    with true <- known?,
         {:ok, to} <- next(name, from),
         {:ok, replaced} <- if(name == :make, do: replaced(record, pair), else: {:ok, []}) do
      {:ok, replaced ++ [{name, pair, to}]}
    else
      _ -> {:error, :invalid_move}
    end
  end

  defp next(name, from) do
    Enum.find_value(@moves, :error, fn
      {^name, ^from, to} -> {:ok, to}
      _ -> nil
    end)
  end

  defp replaced(%{seen: %{generation: generation}} = record, %{generation: generation}) do
    case present(record) do
      nil ->
        {:ok, []}

      {old, state} when old.generation < generation ->
        with {:ok, to} <- next(:replace, state), do: {:ok, [{:replace, old, to}]}

      _ ->
        :error
    end
  end

  defp replaced(_, _), do: :error

  defp apply_change({_, pair, state}, pairs) do
    others = Enum.reject(pairs, fn {other, _} -> other.id == pair.id end)
    if state, do: others ++ [{pair, state}], else: others
  end

  defp log(name, pair) do
    done = %{make: "Made", accept: "Added to Incus", replace: "Replaced", forget: "Removed"}

    Logger.info(
      "#{done[name]}: certificate of generation #{pair.generation} with fingerprint #{pair.fingerprint}"
    )
  end

  # Whether the rename is on the disk is known only after the last flush.
  defp write(record, done) do
    draft = Path.join(record.directory, @draft)

    # An earlier run may have been stopped before it could name its file.
    with :ok <- Files.discard(draft),
         done.("remove an unfinished record"),
         :ok <- Files.create(draft, 0o600, encode(record), done),
         done.("close the record"),
         :ok <- File.rename(draft, Path.join(record.directory, @file_name)),
         done.("name the record"),
         :ok <- Files.flush(record.directory) do
      done.("flush the directory of the record")
      {:ok, record}
    else
      {:error, reason} -> {:error, {:not_written, reason}}
    end
  end

  defp encode(record) do
    CanonicalJSON.encode!(%{
      "format" => @format,
      "seen" => record.seen,
      "pairs" =>
        for {pair, state} <- record.pairs do
          pair |> Map.from_struct() |> Map.put(:state, state)
        end
    })
  end

  defp parse(%{"format" => @format, "seen" => seen, "pairs" => pairs} = document)
       when map_size(document) == 3 and is_list(pairs) do
    with {:ok, seen} <- parse_seen(seen),
         pairs = Enum.map(pairs, &parse_pair/1),
         false <- :error in pairs,
         true <- fits?(pairs, seen),
         do: {:ok, seen, pairs}
  end

  defp parse(_), do: :error

  defp parse_seen(nil), do: {:ok, nil}

  defp parse_seen(
         %{"revision" => revision, "generation" => generation, "content" => content} = seen
       )
       when map_size(seen) == 3 do
    if number?(revision) and number?(generation) and matches?(content, @hex64),
      do: {:ok, %{revision: revision, generation: generation, content: content}},
      else: :error
  end

  defp parse_seen(_), do: :error

  defp parse_pair(
         %{"id" => id, "generation" => generation, "fingerprint" => print, "state" => state} =
           pair
       )
       when map_size(pair) == 4 and state in @states do
    if matches?(id, @id) and number?(generation) and matches?(print, @hex64),
      do: {%Pair{id: id, generation: generation, fingerprint: print}, state},
      else: :error
  end

  defp parse_pair(_), do: :error

  # What no sequence of moves could have written is damaged. The first pair is present, and
  # from then on there is always one, which has the highest generation.
  defp fits?([], _), do: true
  defp fits?(_, nil), do: false

  defp fits?(pairs, seen) do
    ids = for {pair, _} <- pairs, do: pair.id
    generations = for {pair, _} <- pairs, do: pair.generation
    present = for {pair, state} <- pairs, state in @present, do: pair.generation

    ids == Enum.uniq(ids) and generations == Enum.uniq(generations) and
      present == [Enum.max(generations)] and hd(present) <= seen.generation
  end

  defp number?(value), do: is_integer(value) and value > 0
  defp matches?(value, pattern), do: is_binary(value) and Regex.match?(pattern, value)
end
