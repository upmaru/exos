defmodule ExOS.Providers.WebSocket do
  @moduledoc """
  The frames of `/provider/observe`, for the client's side of RFC 6455.

  A provider sends whole text messages, pings and a close. Anything else, such as a
  fragment, a binary message or a masked frame, is invalid.
  """

  @type frame :: {:text, binary()} | {:ping, binary()} | :pong | :close

  @doc "The first frame in `buffer`. A text frame has at most `max` bytes."
  @spec decode(binary(), pos_integer()) :: {:ok, frame(), binary()} | :more | :invalid
  def decode(<<_::9, 126::7, length::16, _::binary>>, _) when length < 126, do: :invalid
  def decode(<<_::9, 127::7, length::64, _::binary>>, _) when length < 65_536, do: :invalid

  def decode(<<head, 0::1, 126::7, length::16, rest::binary>>, max),
    do: frame(head, length, rest, max)

  def decode(<<head, 0::1, 127::7, length::64, rest::binary>>, max),
    do: frame(head, length, rest, max)

  def decode(<<head, 0::1, length::7, rest::binary>>, max) when length < 126,
    do: frame(head, length, rest, max)

  def decode(<<_, 1::1, _::bitstring>>, _), do: :invalid
  def decode(_, _), do: :more

  # The first byte says that the frame is a whole message, and its kind.
  defp frame(0x81, length, rest, max) when length <= max, do: payload(:text, length, rest)

  defp frame(head, length, rest, _) when head in 0x88..0x8A and length < 126,
    do: payload(head, length, rest)

  defp frame(_, _, _, _), do: :invalid

  defp payload(kind, length, rest) do
    case rest do
      <<payload::binary-size(^length), rest::binary>> -> {:ok, message(kind, payload), rest}
      _ -> :more
    end
  end

  defp message(:text, payload), do: {:text, payload}
  defp message(0x89, payload), do: {:ping, payload}
  defp message(0x8A, _), do: :pong
  defp message(0x88, _), do: :close

  @doc "A frame that a client sends. Its payload has at most 65,535 bytes."
  @spec encode(:text | :pong, binary()) :: binary()
  def encode(kind, payload) when byte_size(payload) < 65_536 do
    head = if kind == :text, do: 0x81, else: 0x8A
    mask = :crypto.strong_rand_bytes(4)
    size = byte_size(payload)
    pad = binary_part(:binary.copy(mask, div(size, 4) + 1), 0, size)
    <<head, 1::1, size_field(size)::bitstring, mask::binary, :crypto.exor(payload, pad)::binary>>
  end

  defp size_field(size) when size < 126, do: <<size::7>>
  defp size_field(size), do: <<126::7, size::16>>
end
