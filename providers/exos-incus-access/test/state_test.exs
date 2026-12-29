defmodule ExOS.IncusAccess.StateTest do
  # It captures the log, which all tests share.
  use ExUnit.Case, async: false

  import Bitwise, only: [band: 2]
  import ExUnit.CaptureLog

  alias ExOS.IncusAccess.{AccessList, Certificate, Disk, Lists, Pair, Record, State}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {directory, owner} = Disk.state(tmp)
    {:ok, directory: directory, owner: owner}
  end

  defp open(context, now \\ Lists.now()), do: State.open(context.directory, context.owner, now)

  defp prepared(context, changes \\ %{}, done \\ fn _ -> :ok end) do
    {:ok, record, _} = open(context)
    {:ok, record} = State.prepare(record, Lists.accepted(changes), Lists.now(), done)
    record
  end

  defp accepted(context) do
    record = prepared(context)
    {pair, "made"} = Record.present(record)
    {:ok, record} = Record.move(record, :accept, pair)
    {record, pair}
  end

  defp files(context), do: Disk.snapshot(context.directory)
  defp key(context, pair), do: Path.join([context.directory, Pair.directory(pair), "client.key"])

  describe "what a start or a list finds:" do
    test "nothing, so a list leads to a pair", context do
      assert {:ok, record, :none} = open(context)
      # Before a list nothing is written.
      assert files(context) == %{}

      log =
        capture_log(fn ->
          assert {:ok, record} = State.prepare(record, Lists.accepted(), Lists.now())
          send(self(), {:record, record})
        end)

      assert_received {:record, record}
      assert {pair, "made"} = Record.present(record)
      assert pair.generation == 1
      assert log =~ "Made: certificate of generation 1 with fingerprint #{pair.fingerprint}"

      # Only the owner reads any of it.
      assert [_, _, _, _] = Map.values(files(context))
      for {_, {_, mode, _}} <- files(context), do: assert(band(mode, 0o077) == 0)
      assert {:ok, ^record, {:ok, %{not_after: not_after}}} = open(context)
      assert not_after > Lists.now()
    end

    test "a good pair that Incus has not accepted, which stays", context do
      record = prepared(context)
      before = files(context)
      assert {:ok, ^record, {:ok, _}} = open(context)
      assert {_, "made"} = Record.present(record)
      assert State.prepare(record, Lists.accepted(), Lists.now()) == {:ok, record}
      assert files(context) == before
    end

    test "a good pair with an entry, which stays", context do
      {record, pair} = accepted(context)
      assert {:ok, ^record, {:ok, _}} = open(context)
      later = Lists.accepted(%{"revision" => 13, "projects" => []})
      assert {:ok, record} = State.prepare(record, later, Lists.now())
      assert Record.present(record) == {pair, "accepted"}
      assert record.seen.revision == 13
      assert Pair.directories(context.directory) == {:ok, [%{id: pair.id, generation: 1}]}
    end

    test "a list with a higher generation, so a second pair follows", context do
      {record, old} = accepted(context)
      list = Lists.accepted(%{"revision" => 13, "generation" => 4})
      assert {:ok, record} = State.prepare(record, list, Lists.now())
      assert [{^old, "replaced"}, {new, "made"}] = record.pairs
      assert new.generation == 4
      assert new.id != old.id and new.fingerprint != old.fingerprint
      # The files of the old one stay until its entry is gone.
      assert File.exists?(key(context, old))
      assert {:ok, ^record, {:ok, _}} = open(context)
    end

    test "a certificate that is not valid at this time", context do
      {record, pair} = accepted(context)
      before = files(context)
      {:ok, %{not_after: last}} = Pair.check(pair, context.directory, context.owner, Lists.now())
      day = 86_400_000

      assert {:ok, ^record, {:ok, _}} = open(context, last - 1)
      assert {:ok, ^record, {:error, :not_valid}} = open(context, last)
      assert {:ok, ^record, {:ok, _}} = open(context, Lists.now() - day)
      assert {:ok, ^record, {:error, :not_valid}} = open(context, Lists.now() - day - 1000)
      assert files(context) == before

      list = Lists.accepted(%{"revision" => 13, "generation" => 2})
      assert {:ok, record} = State.prepare(record, list, last)
      assert {:ok, ^record, {:ok, _}} = open(context, last)
    end

    test "an empty directory again, so the next list leads to a new pair", context do
      {_, old} = accepted(context)
      File.rm_rf!(context.directory)
      File.mkdir!(context.directory)
      File.chmod!(context.directory, 0o700)
      assert {new, "made"} = Record.present(prepared(context))
      assert new.id != old.id
    end
  end

  describe "damaged, so no file is changed:" do
    # What an interrupted run left has to stay as well.
    defp damaged(context, pair, damage) do
      left = Path.join(context.directory, "pair-9-" <> String.duplicate("e", 32))
      whole = Path.join(context.tmp_dir, "whole")
      Disk.copy(context.directory, whole)
      File.mkdir!(left)
      damage.()
      before = files(context)
      assert {:error, :state_damaged, found} = open(context)
      assert %{id: pair.id, generation: 1} in found
      assert files(context) == before

      Disk.copy(whole, context.directory)
      assert {:ok, _, {:ok, _}} = open(context)
    end

    test "the record", context do
      {_, pair} = accepted(context)
      path = Path.join(context.directory, "record.json")

      for damage <- [
            fn -> File.rm!(path) end,
            fn -> File.write!(path, "") end,
            fn -> File.chmod!(path, 0o644) end
          ],
          do: damaged(context, pair, damage)
    end

    test "a file of the pair", context do
      {_, pair} = accepted(context)
      directory = Path.join(context.directory, Pair.directory(pair))
      {:ok, other} = Certificate.make("other", Lists.now())

      write = fn name, content ->
        path = Path.join(directory, name)
        File.chmod!(path, 0o600)
        File.write!(path, content)
        File.chmod!(path, 0o400)
      end

      certificate = File.read!(Path.join(directory, "client.crt"))

      for damage <- [
            fn -> write.("client.key", "") end,
            fn -> write.("client.key", binary_part(File.read!(key(context, pair)), 0, 100)) end,
            fn -> write.("client.key", other.key) end,
            fn -> write.("client.crt", other.certificate) end,
            fn -> write.("client.crt", certificate <> certificate) end,
            # They fit each other, but not the record.
            fn ->
              write.("client.crt", other.certificate)
              write.("client.key", other.key)
            end,
            fn -> File.rm!(key(context, pair)) end,
            fn -> File.chmod!(key(context, pair), 0o440) end,
            fn -> File.chmod!(directory, 0o750) end
          ],
          do: damaged(context, pair, damage)
    end

    test "another owner, or a directory that others can use", context do
      {_, pair} = accepted(context)
      found = [%{id: pair.id, generation: 1}]

      assert State.open(context.directory, context.owner + 1, Lists.now()) ==
               {:error, :state_damaged, found}

      File.chmod!(context.directory, 0o750)
      assert open(context) == {:error, :state_damaged, found}
    end

    test "a pair whose directory is gone", context do
      {_, pair} = accepted(context)
      File.rm_rf!(Path.join(context.directory, Pair.directory(pair)))
      before = files(context)
      assert open(context) == {:error, :state_damaged, []}
      assert files(context) == before
    end
  end

  describe "a stop after each operation" do
    defp survives(context, changes, first) do
      run = fn done -> prepared(context, changes, done) end
      first.()
      whole = Path.join(context.tmp_dir, "before")
      Disk.copy(context.directory, whole)
      operations = Disk.operations(run)
      # Two files of a pair, two directories, and two writes of the record.
      assert length(operations) > 25

      for count <- 1..length(operations) do
        Disk.copy(whole, context.directory)
        Disk.stopped(count, run)

        # The next start, and the same list again.
        assert {:ok, record, present} = open(context)
        assert present == :none or match?({:ok, _}, present)
        record = record |> State.prepare(Lists.accepted(changes), Lists.now()) |> elem(1)
        assert {pair, _} = Record.present(record)
        assert {:ok, ^record, {:ok, _}} = open(context)

        # One complete pair for each that the record names, and nothing else.
        named = for {pair, _} <- record.pairs, do: Pair.directory(pair)
        assert Enum.sort(File.ls!(context.directory)) == Enum.sort(["record.json" | named])
        assert pair.generation == Map.get(changes, "generation", 1)
        send(self(), {:pairs, length(record.pairs)})
      end

      length(operations)
    end

    test "leads to one complete first pair", context do
      count = survives(context, %{}, fn -> :ok end)
      for _ <- 1..count, do: assert_received({:pairs, 1})
    end

    test "leads to one complete second pair, and the first one stays until it is forgotten",
         context do
      first = fn -> accepted(context) end
      count = survives(context, %{"revision" => 13, "generation" => 2}, first)
      for _ <- 1..count, do: assert_received({:pairs, 2})
    end
  end

  test "the same revision with other content is refused after a restart", context do
    {private, authority} = Lists.authority()

    accept = fn seen, start, changes ->
      text = Lists.signed(private, Map.put(changes, "start", start))
      AccessList.accept(text, authority, start, seen, Lists.now())
    end

    changes = %{"projects" => ["agents", "builds"]}
    {:ok, list} = accept.(nil, Lists.start(), changes)
    {:ok, record, _} = open(context)
    {:ok, _} = State.prepare(record, list, Lists.now())

    # A new start of the machine, which has another value.
    {:ok, %{seen: seen}, _} = open(context)
    restarted = String.duplicate("1", 32)
    assert {:ok, _} = accept.(seen, restarted, changes)
    assert {:ok, _} = accept.(seen, restarted, %{"projects" => ["builds", "agents"]})

    for other <- [
          %{"projects" => ["agents"]},
          Map.put(changes, "generation", 2),
          Map.put(changes, "revoked", [String.duplicate("a", 64)])
        ],
        do: assert(accept.(seen, restarted, other) == {:error, :revision_conflict})

    assert accept.(seen, restarted, Map.put(changes, "revision", 11)) == {:error, :old_revision}
  end

  test "the private key is in no log, no answer and no other file", context do
    {answers, log} =
      with_log(fn ->
        first = prepared(context)
        {pair, _} = Record.present(first)
        {:ok, second} = Record.move(first, :accept, pair)
        list = Lists.accepted(%{"revision" => 13, "generation" => 2})
        third = State.prepare(second, list, Lists.now())
        opened = open(context)

        # Failures too: a damaged pair, and one that cannot be written.
        {:ok, last} = third
        {new, _} = Record.present(last)
        path = Path.join([context.directory, Pair.directory(new), "client.crt"])
        File.chmod!(path, 0o600)
        failures = [open(context), Certificate.check("x", File.read!(key(context, new)))]
        gone = Path.join(context.tmp_dir, "gone")
        [first, second, third, opened, failures, Pair.make(gone, 1, 0, Lists.now(), & &1)]
      end)

    {:ok, record} = Record.load(context.directory, context.owner)
    said = log <> inspect(answers, limit: :infinity, printable_limit: :infinity)
    assert said =~ "Made: "
    assert [{old, _}, {new, _}] = record.pairs

    for pair <- [old, new], secret <- secrets(File.read!(key(context, pair))) do
      assert :binary.match(said, secret) == :nomatch

      for {path, {:regular, _, content}} <- files(context),
          Path.join(context.directory, path) != key(context, pair),
          do: assert(:binary.match(content, secret) == :nomatch)
    end
  end

  # The key as bytes, as hex, as a list of numbers, and each line of its file.
  defp secrets(pem) do
    [{_, der, _}] = :public_key.pem_decode(pem)
    raw = elem(:public_key.der_decode(:ECPrivateKey, der), 2)
    lines = pem |> String.split("\n") |> Enum.filter(&(byte_size(&1) == 64))
    numbers = raw |> :binary.bin_to_list() |> inspect(limit: :infinity) |> String.slice(1..60)
    [raw, Base.encode16(raw), Base.encode16(raw, case: :lower), numbers | lines]
  end
end
