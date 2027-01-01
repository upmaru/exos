defmodule ExOS.ProviderKit.Frames do
  @moduledoc """
  Takes the payload out of one direction of a WebSocket, as the bytes pass.

  Only data frames count, text and binary. Pings, pongs and close frames do not. A frame can
  arrive in any number of pieces.
  """

  defstruct buffer: "", left: 0, mask: nil, data?: false

  @type t :: %__MODULE__{}

  @doc "Returns the payload in `bytes`, and whether a close frame began in them."
  @spec add(t(), binary()) :: {binary(), boolean(), t()}
  def add(%__MODULE__{buffer: buffer} = frames, bytes),
    do: parse(%{frames | buffer: ""}, buffer <> bytes, [], false)

  @doc "Whether a frame has begun whose payload may still come."
  @spec begun?(t()) :: boolean()
  def begun?(%__MODULE__{} = frames),
    do: frames.buffer != "" or (frames.data? and frames.left > 0)

  defp parse(frames, "", payload, closed?), do: done(frames, payload, closed?)

  defp parse(%{left: left} = frames, bytes, payload, closed?) when left > 0 do
    size = min(left, byte_size(bytes))
    <<part::binary-size(^size), rest::binary>> = bytes
    payload = if frames.data?, do: [payload | unmask(part, frames.mask)], else: payload
    frames = %{frames | left: left - size, mask: rotate(frames.mask, rem(size, 4))}
    parse(frames, rest, payload, closed?)
  end

  defp parse(frames, bytes, payload, closed?) do
    case header(bytes) do
      {code, size, mask, rest} ->
        frames = %{frames | left: size, mask: mask, data?: code in 0..2}
        parse(frames, rest, payload, closed? or code == 8)

      :more ->
        done(%{frames | buffer: bytes}, payload, closed?)
    end
  end

  defp done(frames, payload, closed?), do: {IO.iodata_to_binary(payload), closed?, frames}

  defp header(<<_::4, code::4, masked::1, 126::7, size::16, rest::binary>>),
    do: mask(code, masked, size, rest)

  defp header(<<_::4, code::4, masked::1, 127::7, size::64, rest::binary>>),
    do: mask(code, masked, size, rest)

  defp header(<<_::4, code::4, masked::1, size::7, rest::binary>>) when size < 126,
    do: mask(code, masked, size, rest)

  defp header(_), do: :more

  defp mask(code, 0, size, rest), do: {code, size, nil, rest}
  defp mask(code, 1, size, <<mask::binary-size(4), rest::binary>>), do: {code, size, mask, rest}
  defp mask(_, _, _, _), do: :more

  defp unmask(bytes, nil), do: bytes

  defp unmask(bytes, mask) do
    size = byte_size(bytes)
    :crypto.exor(bytes, binary_part(:binary.copy(mask, div(size, 4) + 1), 0, size))
  end

  defp rotate(nil, _), do: nil

  defp rotate(mask, by) do
    <<first::binary-size(^by), rest::binary>> = mask
    rest <> first
  end
end
