defmodule ExOS.Providers.WebSocketTest do
  use ExUnit.Case, async: true

  alias ExOS.Providers.WebSocket

  @max 262_144

  # What a server sends: unmasked, with the shortest form of the length.
  defp frame(head, payload) when byte_size(payload) < 126,
    do: <<head, byte_size(payload), payload::binary>>

  defp frame(head, payload) when byte_size(payload) < 65_536,
    do: <<head, 126, byte_size(payload)::16, payload::binary>>

  defp frame(head, payload), do: <<head, 127, byte_size(payload)::64, payload::binary>>

  test "a text frame of every length form is one message" do
    for size <- [0, 125, 126, 65_535, 65_536, @max] do
      text = String.duplicate("a", size)
      frame = frame(0x81, text)
      assert WebSocket.decode(frame <> "next", @max) == {:ok, {:text, text}, "next"}

      for cut <- Enum.uniq([0, 1, 2, 3, 9, byte_size(frame) - 1]), cut < byte_size(frame) do
        assert {size, cut, WebSocket.decode(binary_part(frame, 0, cut), @max)} ==
                 {size, cut, :more}
      end
    end
  end

  test "control frames are recognized" do
    assert WebSocket.decode(frame(0x89, "p"), @max) == {:ok, {:ping, "p"}, ""}
    assert WebSocket.decode(frame(0x8A, ""), @max) == {:ok, :pong, ""}
    assert WebSocket.decode(frame(0x88, <<1000::16>>), @max) == {:ok, :close, ""}
  end

  test "anything else is invalid" do
    for bytes <- [
          # A fragment, its continuation, a binary message and a reserved bit.
          frame(0x01, "a"),
          frame(0x80, "a"),
          frame(0x82, "a"),
          frame(0xC1, "a"),
          # A masked frame, a long ping, and a length that is not in its shortest form.
          <<0x81, 0x81, 0::32, "a">>,
          frame(0x89, String.duplicate("a", 126)),
          <<0x81, 126, 1::16, "a">>,
          <<0x81, 127, 1::64, "a">>
        ] do
      assert {bytes, WebSocket.decode(bytes, @max)} == {bytes, :invalid}
    end

    # It is refused before its payload arrives.
    assert WebSocket.decode(<<0x81, 127, @max + 1::64>>, @max) == :invalid
  end

  test "a frame of the client is masked" do
    for {kind, head} <- [text: 0x81, pong: 0x8A], size <- [0, 5, 125, 126, 1_800, 65_535] do
      payload = :crypto.strong_rand_bytes(size)
      long = if size < 126, do: "", else: <<size::16>>
      short = if size < 126, do: size, else: 126

      assert <<^head, 1::1, ^short::7, rest::binary>> = WebSocket.encode(kind, payload)

      assert <<^long::binary-size(byte_size(long)), mask::binary-size(4), masked::binary>> =
               rest

      pad = binary_part(:binary.copy(mask, div(size, 4) + 1), 0, size)
      assert :crypto.exor(masked, pad) == payload
    end
  end
end
