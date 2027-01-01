defmodule ExOS.ProviderKit.Terminal do
  @moduledoc """
  Collects what passes on a terminal in numbered parts, which hold both directions in their
  order.

  A part is a list of pieces: one byte for the direction (0 from the client, 1 to the
  client), the Unix time in milliseconds as 8 bytes, the length as 4 bytes, both big-endian,
  and the bytes. What one direction brings within a second is one piece. A part has at most
  64 KiB.

  At most 1 MiB is taken from each direction, so that a flood of output cannot hide what is
  typed later. The 13 bytes in front of each piece count too, and each part counts 2 KiB for
  every direction in it, which covers its seal. The rest is only counted.
  """

  @part 65_536
  @limit 1_048_576
  @header 13
  @seal 2_048
  @piece_ms 1_000

  defstruct number: 1,
            part: nil,
            used: %{0 => 0, 1 => 0},
            full: [],
            left_out: %{0 => %{}, 1 => %{}}

  @type t :: %__MODULE__{}
  @type direction :: 0 | 1
  @typedoc "`counts` has the bytes of each direction that are in the part."
  @type part :: %{number: pos_integer(), bytes: binary(), counts: %{direction() => pos_integer()}}

  @doc "Takes what fits. Returns the parts that are full now."
  @spec add(t(), direction(), binary(), integer()) :: {[part()], t()}
  def add(%__MODULE__{} = terminal, direction, bytes, now),
    do: take(terminal, direction, bytes, now, [])

  @doc "Ends the open part."
  @spec flush(t()) :: {part() | nil, t()}
  def flush(%__MODULE__{part: nil} = terminal), do: {nil, terminal}

  def flush(%__MODULE__{part: part, number: number} = terminal) do
    pieces =
      for {direction, at, bytes} <- Enum.reverse(part.pieces),
          do: [<<direction, at::64, IO.iodata_length(bytes)::32>> | bytes]

    part = %{number: number, bytes: IO.iodata_to_binary(pieces), counts: part.counts}
    {part, %{terminal | part: nil, number: number + 1}}
  end

  @doc "Counts bytes that are in no part, with the reason."
  @spec leave_out(t(), direction(), String.t(), non_neg_integer()) :: t()
  def leave_out(%__MODULE__{} = terminal, direction, reason, size) do
    counts = Map.update(terminal.left_out[direction], reason, size, &(&1 + size))
    %{terminal | left_out: %{terminal.left_out | direction => counts}}
  end

  defp take(terminal, _, "", _, done), do: {Enum.reverse(done), terminal}

  defp take(terminal, direction, bytes, now, done) do
    part = terminal.part || %{pieces: [], size: 0, counts: %{}}
    header = if continues?(part.pieces, direction, now), do: 0, else: @header
    seal = if Map.has_key?(part.counts, direction), do: 0, else: @seal
    room = @limit - terminal.used[direction] - header - seal
    space = @part - part.size - header

    cond do
      direction in terminal.full ->
        {Enum.reverse(done), leave_out(terminal, direction, "over_limit", byte_size(bytes))}

      space <= 0 ->
        {full, terminal} = flush(terminal)
        take(terminal, direction, bytes, now, [full | done])

      room <= 0 ->
        take(%{terminal | full: [direction | terminal.full]}, direction, bytes, now, done)

      true ->
        size = Enum.min([byte_size(bytes), room, space])
        <<taken::binary-size(^size), rest::binary>> = bytes
        used = Map.update!(terminal.used, direction, &(&1 + header + seal + size))

        part = %{
          pieces: piece(part.pieces, direction, now, header, :binary.copy(taken)),
          size: part.size + header + size,
          counts: Map.update(part.counts, direction, size, &(&1 + size))
        }

        take(%{terminal | part: part, used: used}, direction, rest, now, done)
    end
  end

  defp continues?([{direction, at, _} | _], direction, now), do: (now - at) in 0..(@piece_ms - 1)
  defp continues?(_, _, _), do: false

  defp piece([{direction, at, bytes} | pieces], _, _, 0, taken),
    do: [{direction, at, [bytes | taken]} | pieces]

  defp piece(pieces, direction, now, _, taken), do: [{direction, now, taken} | pieces]
end
