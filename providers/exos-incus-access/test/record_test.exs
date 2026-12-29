defmodule ExOS.IncusAccess.RecordTest do
  # It captures the log, which all tests share.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ExOS.CanonicalJSON
  alias ExOS.IncusAccess.{Disk, Lists, Pair, Record}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {directory, owner} = Disk.state(tmp)
    {:ok, directory: directory, owner: owner, record: seen(Record.new(directory, owner), 1)}
  end

  defp pair(generation, digit) do
    print = String.duplicate(digit, 64)
    %Pair{id: binary_part(print, 0, 32), generation: generation, fingerprint: print}
  end

  defp seen(record, generation) do
    {:ok, record} = Record.see(record, Lists.accepted(%{"generation" => generation}))
    record
  end

  defp moved(record, moves) do
    Enum.reduce(moves, record, fn {name, pair}, record ->
      {:ok, record} = Record.move(record, name, pair)
      record
    end)
  end

  defp file(context), do: File.read!(Path.join(context.directory, "record.json"))
  defp load(context), do: Record.load(context.directory, context.owner)

  # A record with `pair` in this state. Only a second pair can bring it to `replaced`.
  defp in_state(record, pair, state) do
    case state do
      nil -> record
      "made" -> moved(record, make: pair)
      "accepted" -> moved(record, make: pair, accept: pair)
      "replaced" -> record |> moved(make: pair) |> seen(2) |> moved(make: pair(2, "b"))
    end
  end

  defp state(record, pair),
    do: Enum.find_value(record.pairs, fn {known, state} -> known == pair && state end)

  describe "the moves" do
    test "are these and no others" do
      assert Record.moves() == [
               {:make, nil, "made"},
               {:accept, "made", "accepted"},
               {:replace, "made", "replaced"},
               {:replace, "accepted", "replaced"},
               {:forget, "replaced", nil}
             ]
    end

    for from <- [nil, "made", "accepted", "replaced"],
        name <- [:make, :accept, :replace, :forget, :other] do
      # `replace` is in the table, but only as a part of `make`.
      to =
        for {^name, ^from, to} <- Record.moves(), name != :replace, do: to

      @from from
      @name name
      @to to

      test "#{name} from #{from || "none"}", context do
        pair = pair(1, "a")
        record = in_state(context.record, pair, @from)
        before = Disk.snapshot(context.directory)

        case @to do
          [to] ->
            assert {:ok, moved} = Record.move(record, @name, pair)
            assert state(moved, pair) == to
            assert load(context) == {:ok, moved}

          [] ->
            assert Record.move(record, @name, pair) == {:error, :invalid_move}
            assert Disk.snapshot(context.directory) == before
        end
      end
    end

    for from <- ["made", "accepted"] do
      @from from
      test "a new pair replaces one that is #{from}, in one write", context do
        [old, new] = [pair(1, "a"), pair(2, "b")]
        record = context.record |> in_state(old, @from) |> seen(2)

        writes =
          Disk.operations(fn done -> {:ok, _} = Record.move(record, :make, new, done) end)

        assert Enum.count(writes, &(&1 == "name the record")) == 1
        assert {:ok, record} = load(context)
        assert record.pairs == [{old, "replaced"}, {new, "made"}]
        assert Record.present(record) == {new, "made"}
      end
    end

    test "a pair needs the generation of the highest list, and a higher one than before",
         context do
      new = Record.new(context.directory, context.owner)
      made = moved(context.record, make: pair(1, "a"))

      for {record, pair} <- [
            {new, pair(1, "b")},
            {context.record, pair(2, "b")},
            {made, pair(1, "b")},
            {seen(made, 3), pair(2, "b")}
          ] do
        before = Disk.snapshot(context.directory)
        assert Record.move(record, :make, pair) == {:error, :invalid_move}
        assert Disk.snapshot(context.directory) == before
      end
    end

    test "another pair with the ID of a known one is refused", context do
      pair = pair(1, "a")
      record = moved(context.record, make: pair)
      other = %{pair | fingerprint: String.duplicate("c", 64)}
      assert Record.move(record, :accept, other) == {:error, :invalid_move}
      assert Record.move(record, :accept, %{pair | generation: 2}) == {:error, :invalid_move}
      assert load(context) == {:ok, record}
    end

    test "each is one line in the log, with generation and fingerprint", context do
      [old, new] = [pair(1, "a"), pair(2, "b")]

      log = fn fun ->
        capture_log(fn -> send(self(), {:record, fun.()}) end)
        |> String.split("\n")
        |> Enum.flat_map(&(Regex.run(~r/\[info\] (.*)/, &1, capture: :all_but_first) || []))
      end

      of = fn pair ->
        "certificate of generation #{pair.generation} with fingerprint #{pair.fingerprint}"
      end

      assert log.(fn -> moved(context.record, make: old) end) == ["Made: " <> of.(old)]
      assert_received {:record, record}

      assert log.(fn -> moved(record, accept: old) end) == ["Added to Incus: " <> of.(old)]
      assert_received {:record, record}

      assert log.(fn -> record |> seen(2) |> moved(make: new) end) ==
               ["Replaced: " <> of.(old), "Made: " <> of.(new)]

      assert_received {:record, record}
      assert log.(fn -> moved(record, forget: old) end) == ["Removed: " <> of.(old)]
      assert_received {:record, record}

      refused = fn -> {:error, :invalid_move} = Record.move(record, :make, new) end
      assert log.(refused) == []
    end
  end

  describe "a write" do
    test "leaves the old or the new record after a stop at any point", context do
      [old, new] = [pair(1, "a"), pair(2, "b")]
      next = Lists.accepted(%{"revision" => 13, "generation" => 2})

      # Each step starts from the result of the one before.
      steps = [
        &Record.move(&1, :make, old, &2),
        &Record.move(&1, :accept, old, &2),
        &Record.see(&1, next, &2),
        &Record.move(&1, :make, new, &2),
        &Record.move(&1, :forget, old, &2)
      ]

      Enum.reduce(steps, context.record, fn step, record ->
        before = file(context)
        operations = Disk.operations(&step.(record, &1))
        {:ok, moved} = load(context)
        later = file(context)
        assert later != before
        named = Enum.find_index(operations, &(&1 == "name the record")) + 1

        for count <- 1..length(operations) do
          File.write!(Path.join(context.directory, "record.json"), before)
          Disk.stopped(count, &step.(record, &1))

          # The next start sees one of the two, and can finish the step.
          assert file(context) == if(count < named, do: before, else: later)
          assert {:ok, found} = load(context)
          if count < named, do: assert({:ok, ^moved} = step.(found, fn _ -> :ok end))
          assert file(context) == later
          assert File.ls!(context.directory) == ["record.json"]
        end

        moved
      end)
    end

    test "flushes the new file before its name, and the directory after it", context do
      operations =
        Disk.operations(&({:ok, _} = Record.move(context.record, :make, pair(1, "a"), &1)))

      assert operations == [
               "remove an unfinished record",
               "create record.json.new",
               "protect record.json.new",
               "write record.json.new",
               "flush record.json.new",
               "close the record",
               "name the record",
               "flush the directory of the record"
             ]
    end

    test "does not care what an earlier one left", context do
      draft = Path.join(context.directory, "record.json.new")
      before = file(context)

      for left <- ["", "{", before] do
        File.write!(Path.join(context.directory, "record.json"), before)
        File.write!(draft, left)
        assert load(context) == {:ok, context.record}
        assert {:ok, record} = Record.move(context.record, :make, pair(1, "a"))
        assert load(context) == {:ok, record}
        refute File.exists?(draft)
      end
    end

    test "does not follow a link in its place", context do
      other = Path.join(context.tmp_dir, "other")
      File.write!(other, "kept")
      File.ln_s!(other, Path.join(context.directory, "record.json.new"))
      assert {:ok, _} = Record.move(context.record, :make, pair(1, "a"))
      assert File.read!(other) == "kept"
      assert %{type: :regular} = File.lstat!(Path.join(context.directory, "record.json"))
    end

    test "that fails says so, and the record stays", context do
      before = file(context)
      # A directory cannot be removed like a file.
      File.mkdir_p!(Path.join(context.directory, "record.json.new/x"))
      assert {:error, {:not_written, _}} = Record.move(context.record, :make, pair(1, "a"))
      assert file(context) == before
      assert load(context) == {:ok, context.record}
    end

    test "is left out if the list is the same", context do
      again = Lists.accepted(%{"issued_at" => 1})
      assert Disk.operations(&({:ok, _} = Record.see(context.record, again, &1))) == []
    end
  end

  describe "a record is damaged if" do
    setup context do
      [old, new] = [pair(1, "a"), pair(2, "b")]
      moved(context.record |> moved(make: old) |> seen(2), make: new)
      {:ok, document: JSON.decode!(file(context))}
    end

    defp damaged(context, content) do
      path = Path.join(context.directory, "record.json")
      File.write!(path, content)
      assert load(context) == {:error, :state_damaged}, inspect(content)
      assert File.read!(path) == content
    end

    test "it is not the canonical JSON of one", context do
      whole = file(context)

      for content <- [
            "",
            "{}",
            "[]",
            "null",
            binary_part(whole, 0, 100),
            whole <> "\n",
            String.duplicate(" ", 70_000),
            Jason.encode!(context.document, pretty: true)
          ],
          do: damaged(context, content)
    end

    test "a field is missing, unknown or has another value", context do
      %{"pairs" => [old, new], "seen" => seen} = document = context.document
      with_pairs = &%{document | "pairs" => &1}

      documents =
        for(field <- Map.keys(document), do: Map.delete(document, field)) ++
          for(field <- Map.keys(seen), do: %{document | "seen" => Map.delete(seen, field)}) ++
          for(field <- Map.keys(old), do: with_pairs.([Map.delete(old, field), new])) ++
          [
            Map.put(document, "more", 1),
            %{document | "format" => "exos-incus-access-record/2"},
            %{document | "seen" => nil},
            %{document | "seen" => Map.put(seen, "more", 1)},
            %{document | "seen" => %{seen | "revision" => 0}},
            %{document | "seen" => %{seen | "generation" => 1}},
            %{document | "seen" => %{seen | "content" => "x"}},
            %{document | "pairs" => nil},
            with_pairs.([Map.put(old, "more", 1), new]),
            with_pairs.([%{old | "id" => "../x"}, new]),
            with_pairs.([%{old | "fingerprint" => ""}, new]),
            with_pairs.([%{old | "generation" => "1"}, new]),
            with_pairs.([%{old | "state" => "other"}, new])
          ]

      for document <- documents, do: damaged(context, CanonicalJSON.encode!(document))
    end

    test "no moves lead to it", context do
      %{"pairs" => [old, new]} = document = context.document

      for pairs <- [
            [old],
            [%{old | "state" => "made"}, new],
            [old, %{new | "state" => "replaced"}],
            [old, %{new | "id" => old["id"]}],
            [%{old | "generation" => 2}, new],
            [%{old | "state" => "accepted"}, %{new | "state" => "replaced"}]
          ],
          do: damaged(context, CanonicalJSON.encode!(%{document | "pairs" => pairs}))
    end

    test "it has another mode, type or owner", context do
      path = Path.join(context.directory, "record.json")
      assert Record.load(context.directory, context.owner + 1) == {:error, :state_damaged}

      for mode <- [0o640, 0o604, 0o400, 0o700] do
        File.chmod!(path, mode)
        assert load(context) == {:error, :state_damaged}
      end

      File.chmod!(path, 0o600)
      assert {:ok, _} = load(context)
      File.rename!(path, path <> ".moved")
      File.ln_s!(path <> ".moved", path)
      assert load(context) == {:error, :state_damaged}
    end
  end
end
