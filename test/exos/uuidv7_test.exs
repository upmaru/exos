defmodule ExOS.UUIDv7Test do
  use ExUnit.Case, async: true

  alias ExOS.UUIDv7

  @canonical ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

  defp bits(uuid), do: uuid |> String.replace("-", "") |> Base.decode16!(case: :lower)

  test "generates canonical lowercase hyphenated strings" do
    for _ <- 1..200, do: assert(UUIDv7.generate() =~ @canonical)
  end

  test "sets the version and RFC variant bits and keeps the rest random" do
    ids = for _ <- 1..200, do: UUIDv7.generate(1_765_400_000_000)

    for id <- ids do
      assert <<1_765_400_000_000::48, 7::4, _::12, 0b10::2, _::62>> = bits(id)
    end

    assert ids |> Enum.uniq() |> length() == 200
  end

  test "carries the Unix millisecond timestamp" do
    before = System.system_time(:millisecond)
    {:ok, ms} = UUIDv7.timestamp(UUIDv7.generate())
    assert ms in before..System.system_time(:millisecond)
    assert UUIDv7.timestamp(UUIDv7.generate(0)) == {:ok, 0}
    assert UUIDv7.timestamp(UUIDv7.generate(0xFFFFFFFFFFFF)) == {:ok, 0xFFFFFFFFFFFF}
  end

  test "IDs from later milliseconds sort after earlier ones" do
    base = 1_765_400_000_000

    ids =
      for ms <- base..(base + 999)//7, _ <- 1..3, do: {ms, UUIDv7.generate(ms)}

    for [{ms_a, a}, {ms_b, b}] <- Enum.chunk_every(ids, 2, 1, :discard), ms_a < ms_b do
      assert a < b
    end

    first = UUIDv7.generate()
    Process.sleep(2)
    assert first < UUIDv7.generate()
  end

  test "refuses timestamps outside 48 bits" do
    assert_raise FunctionClauseError, fn -> UUIDv7.generate(-1) end
    assert_raise FunctionClauseError, fn -> UUIDv7.generate(0x1000000000000) end
  end

  test "casts, loads and dumps the canonical string" do
    id = UUIDv7.generate()

    assert UUIDv7.cast(id) == {:ok, id}
    assert UUIDv7.cast(String.upcase(id)) == {:ok, id}
    assert UUIDv7.load(id) == {:ok, id}
    assert UUIDv7.dump(id) == {:ok, id}
    assert UUIDv7.autogenerate() =~ @canonical
    assert UUIDv7.type() == :string
  end

  test "refuses other UUID versions, variants and shapes" do
    v4 = Ecto.UUID.generate()
    id = UUIDv7.generate()
    <<head::binary-19, _variant, rest::binary>> = id

    for value <- [
          v4,
          head <> "c" <> rest,
          String.replace(id, "-", ""),
          "{" <> id <> "}",
          id <> "0",
          "",
          "not-a-uuid"
        ] do
      assert UUIDv7.cast(value) == :error
      assert UUIDv7.load(value) == :error
      assert UUIDv7.dump(value) == :error
    end

    assert UUIDv7.cast(nil) == :error
    assert UUIDv7.cast(123) == :error
    assert UUIDv7.timestamp(v4) == :error
  end
end
