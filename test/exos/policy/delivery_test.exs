defmodule ExOS.Policy.DeliveryTest do
  @moduledoc """
  The document that the host delivers as a file, and the report about it.

  `test/fixtures/exos-policy-report-v1-*.json` are the contract of the report with its
  readers, for each state and for each field that can be null.
  """
  use ExOS.DataCase

  import Bitwise, only: [band: 2]
  import ExOS.PolicyFixtures
  import ExUnit.CaptureLog

  alias ExOS.{CanonicalJSON, Journal, Policy}
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.Entry
  alias ExOS.Policy.{Delivery, Document, Installation, Revision, Store}

  @moduletag :tmp_dir

  @now 1_800_000_000_000
  @minute 60_000
  @host "mac-1"
  @modes [baseline: "macus", standalone: "operator"]

  setup %{tmp_dir: dir} do
    # An account cannot make a file that belongs to root, so the store looks for this one.
    %{uid: uid} = File.stat!(dir)
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @now)
    Process.put(:clock, clock)

    {public, _} = keypair()
    seed = seed(public)
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    host(seed, @host)

    {:ok,
     uid: uid,
     seed: seed,
     document: Path.join(dir, "policy"),
     report: Path.join(dir, "policy.json")}
  end

  # Helpers. A restart keeps the database and loses everything in memory.

  defp host(seed, id), do: Keys.put(%{seed | host_id: id, targets: [target(), id]})
  defp advance(ms), do: :atomics.add(Process.get(:clock), 1, ms)

  defp options(context, mode \\ :baseline, overrides \\ []) do
    clock = Process.get(:clock)

    [
      mode: mode,
      issuer: @modes[mode],
      file: context.document,
      report: context.report,
      owner: context.uid,
      clock: fn -> :atomics.get(clock, 1) end
    ]
    |> Keyword.merge(overrides)
  end

  defp start(options), do: start_supervised!({Store, options})

  defp restart(options) do
    if Process.whereis(Store), do: stop_supervised!(Store)
    start(options)
  end

  defp tick do
    send(Store, :tick)
    :sys.get_state(Store)
  end

  # What the timer does every five seconds.
  defp look do
    send(Store, :look)
    :sys.get_state(Store)
  end

  # A read of the file that hangs, as if the disk did not answer. The file itself stays as
  # it is. Returns what lets the reader go.
  defp hang(%{document: file, uid: uid}, inside \\ & &1.()) do
    pipe = file <> ".pipe"
    {_, 0} = System.cmd("mkfifo", ["-m", "600", pipe])
    checked = File.lstat!(file)
    test = self()

    inside.(fn ->
      before = Process.get(Delivery, [])
      # Nobody writes, so it would wait for ever, however long this is.
      {:error, :document_unreadable} = Delivery.read_checked(pipe, checked, uid, 100)
      [{reader, _} | _] = Process.get(Delivery)
      # Otherwise nobody reads it, because it counted as a file that somebody waits for.
      false = List.keymember?(before, reader, 0)
      send(test, {:reader, reader})
    end)

    assert_received {:reader, reader}
    ref = Process.monitor(reader)

    fn ->
      # A writer lets everybody go who waits for one.
      {_, 0} = System.cmd("sh", ["-c", ": > \"$0\"", pipe])
      assert_receive {:DOWN, ^ref, _, _, _}, 15_000
      File.rm!(pipe)
    end
  end

  # The same in the process of the store, which remembers its own reader.
  defp hang_store(context) do
    hang(context, fn read -> :sys.replace_state(Store, &(read.() && &1)) end)
  end

  # Whether a look read the file. It writes a report each time that it does.
  defp read?(%{report: path}) do
    :ok = Delivery.remove(path)
    look()
    File.exists?(path)
  end

  defp json(kind, overrides \\ %{}),
    do:
      kind
      |> to_string()
      |> fields(Map.put_new(overrides, "target", @host))
      |> CanonicalJSON.encode!()

  # The hash of the bytes and the digest of the document differ with the line break.
  defp line(kind, overrides \\ %{}), do: json(kind, overrides) <> "\n"

  # As a provisioner does it: a new file, and then a rename.
  defp deliver(file, bytes) do
    File.write!(file <> ".draft", bytes)
    File.chmod!(file <> ".draft", 0o640)
    File.rename!(file <> ".draft", file)
    bytes
  end

  defp grant_as_owner(overrides) do
    assert {:ok, :activated} =
             Store.activate_owner_grants(json("owner_grants", overrides), "owner")
  end

  defp report(%{report: path}), do: path |> File.read!() |> Jason.decode!()
  defp outcome(context), do: report(context)["document"] |> Map.take(~w(state reason))
  defp refused(reason), do: %{"state" => "refused", "reason" => reason}
  defp active, do: %{"state" => "active", "reason" => nil}
  defp missing, do: %{"state" => "missing", "reason" => nil}

  defp fixture(name),
    do: "test/fixtures/exos-policy-report-v1-#{name}.json" |> File.read!() |> Jason.decode!()

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  # Count document activations separately from their namespace entries and the reader key.
  defp entries do
    from(e in Entry, where: e.kind == "policy" and is_nil(e.namespace), order_by: e.sequence)
    |> Repo.all()
    |> Enum.reject(&(Journal.metadata(&1)["event"] == "reader_key"))
  end

  defp revisions, do: Repo.all(from r in Revision, order_by: r.id, select: {r.kind, r.revision})
  defp stored, do: with({:ok, %{documents: documents}} <- Store.snapshot(), do: documents)

  defp decide(plan \\ plan()) do
    with {:ok, policy} <- Store.current(),
         do: Policy.evaluate(policy, plan, nil, :atomics.get(Process.get(:clock), 1))
  end

  defp refuse_entries do
    Repo.query!("""
    CREATE TRIGGER full BEFORE INSERT ON journal_entries
    BEGIN SELECT RAISE(ABORT, 'no space'); END
    """)
  end

  defp accept_entries, do: Repo.query!("DROP TRIGGER full")

  test "file delivery never confirms a damaged standalone revision from cache", context do
    bytes = deliver(context.document, json(:standalone))
    start(options(context, :standalone))
    assert {:ok, _} = Store.current()
    assert {1, _} = Repo.update_all(Revision, set: [document: "{"])

    for document <- [json(:standalone, %{"revision" => 2}), bytes] do
      deliver(context.document, document)
      look()
      assert outcome(context) == refused("policy_untrusted")
      assert {:error, :policy_untrusted} = Store.current()
      assert revisions() == [{:standalone, 1}]
    end
  end

  describe "a delivered document" do
    for {mode, issuer} <- @modes do
      test "is active in #{mode} mode when the start returns, with one activation", context do
        %{document: file} = context
        deliver(file, json(unquote(mode)))
        start(options(context, unquote(mode)))

        assert [%{kind: unquote(mode), revision: 1, digest: digest}] = stored()
        assert outcome(context) == active()

        assert [%{principal: "system:exos", target: @host, gateway: nil} = entry] = entries()

        assert Journal.metadata(entry) == %{
                 "event" => unquote(to_string(mode)),
                 "revision" => 1,
                 "digest" => digest
               }

        assert entry.content_sha256 == nil

        opened = Repo.one!(from e in Entry, where: not is_nil(e.namespace))

        assert {opened.target, opened.namespace, opened.principal} ==
                 {target(), "agents", "system:exos"}

        assert Journal.metadata(opened) == %{
                 "event" => "namespace_opened",
                 "activation_sequence" => entry.sequence
               }

        assert %{issuer: unquote(issuer)} = hd(stored())
      end

      test "that did not change activates nothing again in #{mode} mode", context do
        %{document: file} = context
        deliver(file, json(unquote(mode)))
        start(options(context, unquote(mode)))
        restart(options(context, unquote(mode)))
        assert outcome(context) == active()
        assert length(entries()) == 1
        assert Repo.aggregate(from(e in Entry, where: not is_nil(e.namespace)), :count) == 1
        assert revisions() == [{unquote(mode), 1}]
      end

      test "with a higher revision replaces the stored one in #{mode} mode", context do
        %{document: file} = context
        deliver(file, json(unquote(mode)))
        start(options(context, unquote(mode)))
        deliver(file, json(unquote(mode), %{"revision" => 7}))
        restart(options(context, unquote(mode)))
        assert outcome(context) == active()
        assert %{"active" => %{"revision" => 7}, "highest_revision" => 7} = report(context)
        assert [_, entry] = entries()
        assert %{"revision" => 7} = Journal.metadata(entry)
      end

      test "with a used revision keeps the stored one in #{mode} mode", context do
        %{document: file} = context
        deliver(file, json(unquote(mode), %{"revision" => 5}))
        start(options(context, unquote(mode)))

        for {revision, reason} <- [{4, "policy_older"}, {5, "policy_revision_conflict"}] do
          deliver(file, json(unquote(mode), %{"revision" => revision, "grants" => []}))
          restart(options(context, unquote(mode)))
          assert outcome(context) == refused(reason)
          assert %{"active" => %{"revision" => 5}, "highest_revision" => 5} = report(context)
          assert [%{revision: 5, grants: [_]}] = stored()
          assert length(entries()) == 1
        end
      end

      test "that is wrong keeps the stored one in #{mode} mode", context do
        %{document: file} = context
        deliver(file, json(unquote(mode)))
        start(options(context, unquote(mode)))
        other = Enum.find(Keyword.keys(@modes), &(&1 != unquote(mode)))
        next = &json(unquote(mode), Map.put(&1, "revision", 2))

        for {bytes, reason} <- [
              {"", "policy_malformed"},
              {"{\"format\":", "policy_malformed"},
              {next.(%{"surprise" => 1}), "policy_malformed"},
              {next.(%{"format" => "exos-policy/2"}), "policy_format_unsupported"},
              {json(other, %{"revision" => 2}), "policy_wrong_mode"},
              {json("owner_grants", %{"revision" => 2}), "policy_wrong_mode"},
              {next.(%{"issuer" => "somebody"}), "policy_wrong_issuer"},
              {next.(%{"target" => "mac-2"}), "policy_wrong_target"},
              {next.(%{"expires_at" => @now}), "policy_not_valid"},
              {next.(%{"not_before" => @now + 1}), "policy_not_valid"}
            ] do
          deliver(file, bytes)
          restart(options(context, unquote(mode)))
          assert outcome(context) == refused(reason)
          assert report(context)["document"]["sha256"] == sha256(bytes)
          assert [%{revision: 1}] = stored()
          assert length(entries()) == 1
        end
      end

      test "that is gone keeps the stored one in #{mode} mode", context do
        %{document: file} = context
        deliver(file, json(unquote(mode)))
        start(options(context, unquote(mode)))
        File.rm!(file)
        restart(options(context, unquote(mode)))
        assert outcome(context) == missing()
        assert %{"active" => %{"revision" => 1}} = report(context)
        assert [%{revision: 1}] = stored()
      end

      test "of an earlier installation of this host counts again in #{mode} mode", context do
        %{document: file, seed: seed} = context
        deliver(file, json(unquote(mode), %{"revision" => 3}))
        start(options(context, unquote(mode)))

        host(seed, "mac-2")
        :sys.get_state(Store)
        assert outcome(context) == refused("policy_wrong_target")

        assert %{"target" => "mac-2", "active" => nil, "highest_revision" => nil} =
                 report(context)

        assert {:error, :policy_incomplete} = Store.current()

        host(seed, @host)
        :sys.get_state(Store)
        assert outcome(context) == active()
        assert [%{revision: 3}] = stored()
        assert length(entries()) == 2
        assert Repo.aggregate(from(e in Entry, where: not is_nil(e.namespace)), :count) == 2
        assert Repo.aggregate(Installation, :count) == 3
      end
    end

    test "that is missing or refused leaves a host without a policy running", context do
      for bytes <- [nil, "{}"] do
        if bytes, do: deliver(context.document, bytes)
        restart(options(context))
        assert Process.alive?(Process.whereis(Store))
        assert {:error, :policy_incomplete} = Store.current()
        assert %{"active" => nil, "highest_revision" => nil} = report(context)
      end
    end

    test "comes before the listener" do
      # The first child to start is the last one here. The start of the store returns after
      # the activation, as the tests above show.
      order = ExOS.Supervisor |> Supervisor.which_children() |> Enum.map(&elem(&1, 0))
      started = Enum.reverse(order)
      store = Enum.find_index(started, &(&1 == Store))
      listener = Enum.find_index(started, &(&1 == ExOS.Web.Endpoint))
      assert is_integer(store) and store < listener
    end

    test "is in force before anybody can read a restored older one", context do
      wide = %{"grants" => [grant(%{"namespaces" => ["agents", "builds"]})]}
      deliver(context.document, json("baseline", wide))
      start(options(context))
      grant_as_owner(wide)
      builds = plan(%{namespace: "builds"})
      assert {:allow, _} = decide(builds)

      # The database is now the backup. The file is newer and names one project less.
      deliver(context.document, json("baseline", %{"revision" => 2}))
      stop_supervised!(Store)
      test = self()
      clock = Process.get(:clock)

      # The store asks for the time while it opens the policy, before it is ready.
      look = fn ->
        # `current/0` asks for the time too.
        if self() == Process.whereis(Store) and Process.put(:looking, true) == nil do
          send(test, {:seen, Store.current()})
          Process.delete(:looking)
        end

        :atomics.get(clock, 1)
      end

      start(options(context, :baseline, clock: look))
      assert_received {:seen, {:error, :policy_unavailable}}
      seen = for {:seen, {:ok, policy}} <- messages(), do: policy
      assert Enum.all?(seen, &(Policy.identity(&1).baseline_revision == 2))
      assert {:deny, _} = decide(builds)
      assert {:allow, _} = decide()
    end

    defp messages do
      {:messages, messages} = Process.info(self(), :messages)
      messages
    end

    test "waits for a seed", context do
      deliver(context.document, json("baseline"))
      Keys.put({:error, :no_seed})
      start(options(context))
      assert outcome(context) == refused("policy_host_unknown")
      assert %{"target" => nil, "active" => nil} = report(context)

      host(context.seed, @host)
      :sys.get_state(Store)
      assert outcome(context) == active()
      assert [%{revision: 1}] = stored()
    end

    test "is taken as soon as a database that was not there at first accepts it", context do
      deliver(context.document, json("baseline"))

      # The policy cannot be opened at all.
      Repo.query!("ALTER TABLE policy_installations RENAME TO away")
      start(options(context))
      assert outcome(context) == refused("policy_unavailable")
      assert %{"target" => @host, "active" => nil} = report(context)
      Repo.query!("ALTER TABLE away RENAME TO policy_installations")
      tick()
      assert outcome(context) == active()
      assert [%{revision: 1}] = stored()

      # The policy is open, and only the activation fails. The entry and it stand together.
      deliver(context.document, json("baseline", %{"revision" => 2}))
      refuse_entries()
      restart(options(context))
      assert outcome(context) == refused("policy_unavailable")
      assert [%{revision: 1}] = stored()
      assert revisions() == [baseline: 1]
      accept_entries()
      tick()
      assert outcome(context) == active()
      assert [%{revision: 2}] = stored()
      assert length(entries()) == 2
    end

    test "is active once it is stored, whatever fails after that", context do
      deliver(context.document, json("baseline"))
      start(options(context))

      # The tables are away from the commit on, or no connection answers this process.
      for {revision, break, repair} <- [
            {2, &rename_after_commit/0,
             fn -> Repo.query!("ALTER TABLE away RENAME TO policy_revisions") end},
            {3, &disconnect_before_commit/0, fn -> :ok end}
          ] do
        bytes = deliver(context.document, json("baseline", %{"revision" => revision}))
        {:ok, %{digest: digest}} = Document.parse(bytes)

        stop_supervised!(Store)
        break.()
        log = capture_log(fn -> start(options(context)) end)
        :telemetry.detach("break")

        assert outcome(context) == active()

        assert %{"highest_revision" => ^revision, "active" => active} = report(context)
        assert active == %{"revision" => revision, "digest" => digest}
        refute log =~ "refused"
        repair.()
        restart(options(context))
        assert [%{revision: ^revision}] = stored()
        assert outcome(context) == active()
        assert length(entries()) == revision
      end
    end

    # The writer renames the table right after it has stored the document.
    defp rename_after_commit do
      on_query(fn query ->
        cond do
          query =~ ~s(INSERT INTO "policy_revisions") -> Process.put(:stored, true)
          query == "commit" and Process.delete(:stored) -> rename()
          true -> :ok
        end
      end)
    end

    defp rename, do: Repo.query!("ALTER TABLE policy_revisions RENAME TO away")

    # From its last read before the activation on, the store asks a pool that is not there.
    defp disconnect_before_commit do
      {:ok, repo} = Repo.start_link(name: nil, database: ":memory:", pool_size: 1)
      [{pool, _, _, _}] = Supervisor.which_children(repo)
      :ok = Supervisor.terminate_child(repo, pool)

      on_query(fn query ->
        highest? = query =~ ~s(FROM "policy_revisions") and query =~ "LIMIT 1"

        # It asks for the highest revision before the activation and again in it.
        if self() == Process.whereis(Store) and highest? and Process.put(:asked, true),
          do: Repo.put_dynamic_repo(repo)
      end)
    end

    defp on_query(fun) do
      run = fn _, _, %{query: query}, _ -> fun.(query) end
      :ok = :telemetry.attach("break", [:ex_os, :repo, :query], run, nil)
      on_exit(fn -> :telemetry.detach("break") end)
    end

    test "is refused with settings that are not valid", context do
      deliver(context.document, json("baseline"))
      start(options(context, :baseline, issuer: "two words"))
      assert outcome(context) == refused("policy_settings_invalid")
      assert %{"mode" => "baseline", "target" => @host, "active" => nil} = report(context)

      # The format of the report has no name for another mode.
      log =
        capture_log(fn -> restart(options(context, :baseline, mode: :unknown)) end)

      assert log =~ "policy_settings_invalid"
      refute File.exists?(context.report)
    end

    test "is not looked for without a configured file", context do
      deliver(context.document, json("baseline"))
      start(Keyword.drop(options(context), [:file]))
      assert {:error, :policy_incomplete} = Store.current()
      refute File.exists?(context.report)
    end
  end

  describe "the file" do
    test "can have 256 KiB and not one byte more", context do
      %{document: file} = context
      document = json("baseline")
      full = document <> String.duplicate(" ", 262_144 - byte_size(document))
      deliver(file, full <> " ")
      start(options(context))
      assert outcome(context) == refused("document_too_large")
      assert report(context)["document"]["sha256"] == nil
      assert stored() == []

      deliver(file, full)
      restart(options(context))
      assert outcome(context) == active()
      assert report(context)["document"]["sha256"] == sha256(full)
    end

    test "has to belong to root", context do
      %{document: file, uid: uid} = context
      deliver(file, json("baseline"))
      assert uid != 0, "run the tests with an account of their own"
      assert {:error, :document_unreadable} = Delivery.read(file)
      assert {:ok, _} = Delivery.read(file, uid)
      # A file that every system has.
      assert %{uid: 0} = File.stat!("/etc/passwd")
      assert {:ok, _} = Delivery.read("/etc/passwd")

      start(Keyword.delete(options(context), :owner))
      assert outcome(context) == refused("document_unreadable")
      assert stored() == []
    end

    test "cannot be one that somebody else can write", context do
      %{document: file, uid: uid} = context
      deliver(file, json("baseline"))

      for mode <- [0o660, 0o642, 0o666] do
        File.chmod!(file, mode)
        assert {:error, :document_unreadable} = Delivery.read(file, uid)
      end

      start(options(context))
      assert outcome(context) == refused("document_unreadable")
      File.chmod!(file, 0o640)
      restart(options(context))
      assert outcome(context) == active()
    end

    test "cannot be a link, a pipe or a directory, and none of them stops ExOS", context do
      %{document: file, uid: uid} = context
      target = deliver(file <> ".target", json("baseline")) && file <> ".target"
      assert {:ok, _} = Delivery.read(target, uid)

      for make <- [
            fn -> File.ln_s!(target, file) end,
            # Whoever opens it for reading waits for a writer.
            fn -> {_, 0} = System.cmd("mkfifo", ["-m", "600", file]) end,
            fn -> File.mkdir!(file) end
          ] do
        make.()
        restart(options(context))
        assert outcome(context) == refused("document_unreadable")
        assert report(context)["document"]["sha256"] == nil
        File.rm_rf!(file)
      end
    end

    test "cannot be a pipe either whose writer has a document", context do
      %{document: file, uid: uid} = context
      deliver(file <> ".source", json("baseline"))
      {_, 0} = System.cmd("mkfifo", ["-m", "600", file])
      write = ["-c", "cat \"$0.source\" > \"$0\"", file]
      writer = Task.async(fn -> System.cmd("sh", write) end)
      assert {:error, :document_unreadable} = Delivery.read(file, uid)
      # ExOS did not even open it, so the document is still there.
      assert {document, 0} = System.cmd("cat", [file])
      assert document == json("baseline")
      assert {_, 0} = Task.await(writer)
    end

    test "that is open has to be the one that was checked", context do
      %{document: file, uid: uid} = context
      deliver(file, json("baseline"))
      checked = File.lstat!(file)
      assert {:ok, _} = Delivery.read_checked(file, checked, uid)

      # Each of them came after the check. The link leads to a file that would be accepted.
      other = file <> ".other"
      deliver(other, json("baseline", %{"revision" => 2}))
      assert {:ok, _} = Delivery.read(other, uid)
      File.rename!(file, file <> ".old")
      assert {:error, :document_unreadable} = Delivery.read_checked(file, checked, uid)
      File.ln_s!(other, file)
      assert {:error, :document_unreadable} = Delivery.read_checked(file, checked, uid)
      File.rename!(other, file)
      assert {:error, :document_unreadable} = Delivery.read_checked(file, checked, uid)
      assert {:ok, _} = Delivery.read(file, uid)

      # The same number on another device is another file.
      File.rename!(file <> ".old", file)
      elsewhere = %{checked | major_device: checked.major_device + 1}
      assert {:error, :document_unreadable} = Delivery.read_checked(file, elsewhere, uid)
      assert {:ok, _} = Delivery.read_checked(file, checked, uid)
    end

    test "that became a pipe after the check stops nobody, and has one reader", context do
      %{document: file, uid: uid} = context
      deliver(file, json("baseline"))
      release = hang(context)
      refute_received _

      # Another reader would take another thread. So nobody opens this file for now.
      assert {:error, :document_unreadable} = Delivery.read(file, uid)

      # A file that replaces it is another one, and the reader before keeps nobody from it.
      deliver(file, json("baseline", %{"revision" => 2}))
      assert {:ok, bytes} = Delivery.read(file, uid)
      assert bytes == json("baseline", %{"revision" => 2})

      # Of another size, because it can get the inode of the first one in the same second.
      other = file <> ".other"
      deliver(other, json("baseline", %{"revision" => 1_000}))
      again = hang(%{context | document: other})
      assert {:ok, _} = Delivery.read(file, uid)
      again.()
      release.()
      refute_received _
    end

    test "is not read while four readers wait, each for another file", context do
      %{document: file, uid: uid} = context
      deliver(file, json("baseline"))

      [first | others] =
        for n <- 1..4 do
          assert {:ok, _} = Delivery.read(file, uid)
          # Each has another size, so none is taken for a file before.
          other = "#{file}.#{n}"
          deliver(other, json("baseline", %{"revision" => 10 ** n}))
          hang(%{context | document: other})
        end

      assert {:error, :document_unreadable} = Delivery.read(file, uid)
      refute_received _
      first.()
      assert {:ok, _} = Delivery.read(file, uid)
      Enum.each(others, & &1.())
    end

    test "is read again by the same process once its reader is gone", context do
      %{document: file, uid: uid} = context
      deliver(file, json("baseline"))
      release = hang(context)
      assert {:error, :document_unreadable} = Delivery.read(file, uid)
      release.()
      assert {:ok, _} = Delivery.read(file, uid)
    end

    test "that ExOS may not open is refused, not missing", context do
      deliver(context.document, json("baseline"))
      File.chmod!(context.document, 0o000)
      start(options(context))
      assert outcome(context) == refused("document_unreadable")
    end
  end

  describe "a stop because of the clock" do
    # Owner grants expire, and then the clock goes back to before that.
    setup context do
      deliver(context.document, json("baseline"))
      start(options(context))
      grant_as_owner(%{"expires_at" => @now + 10 * @minute})
      assert {:allow, _} = decide()
      advance(11 * @minute)
      assert {:error, :policy_not_valid} = Store.current()
      tick()
      advance(-5 * @minute)
      :ok
    end

    test "stays after a restart with the same document", context do
      restart(options(context))
      assert outcome(context) == active()
      assert {:error, :clock_unreliable} = Store.current()

      # It was saved, so it also stays when the clock is right again.
      :sys.get_state(Store)
      advance(4 * @minute)
      restart(options(context))
      assert {:error, :clock_unreliable} = Store.current()
      assert length(entries()) == 2
    end

    test "stays if the same document is written again while ExOS runs", context do
      assert {:error, :clock_unreliable} = Store.current()
      %{inode: before} = File.stat!(context.document)
      deliver(context.document, json("baseline"))
      assert File.stat!(context.document).inode != before
      File.rm!(context.report)

      # The policy opens again without a restart, and with it the file.
      Keys.put({:error, :no_seed})
      :sys.get_state(Store)
      host(context.seed, @host)
      :sys.get_state(Store)
      assert outcome(context) == active()
      assert {:error, :clock_unreliable} = Store.current()
    end

    test "ends with a higher revision", context do
      restart(options(context))
      assert {:error, :clock_unreliable} = Store.current()
      deliver(context.document, json("baseline", %{"revision" => 2}))
      restart(options(context))
      assert outcome(context) == active()
      assert {:allow, _} = decide()
    end
  end

  describe "while ExOS runs" do
    setup context do
      deliver(context.document, json("baseline"))
      start(options(context))
      {:ok, store: Process.whereis(Store)}
    end

    test "the timer finds each new file, and the process stays", context do
      for revision <- 2..3 do
        deliver(context.document, json("baseline", %{"revision" => revision}))
        # The timer needs five seconds. The limit is only for a test that would never end.
        assert eventually(fn -> report(context)["active"]["revision"] == revision end, 30_000)
      end

      assert outcome(context) == active()
      assert Process.whereis(Store) == context.store
      assert length(entries()) == 3
    end

    defp eventually(done, left) when left <= 0, do: done.()

    defp eventually(done, left) do
      done.() or
        (
          Process.sleep(50)
          eventually(done, left - 50)
        )
    end

    test "a file that did not change is not read again", context do
      refute read?(context)
      refute read?(context)

      # The same content in a new file is read, and activates nothing.
      deliver(context.document, json("baseline"))
      assert read?(context)
      assert outcome(context) == active()
      refute read?(context)
      assert length(entries()) == 1
    end

    test "the last of two files of the same second counts, whatever the inode", context do
      # The file system gives times in whole seconds. The store looks within that second.
      %{ctime: second} = File.stat!(context.document, time: :posix)
      :atomics.put(Process.get(:clock), 1, second * 1000)
      assert Delivery.mark(context.document, second * 1000 + 1999) == nil
      assert Delivery.mark(context.document, second * 1000 - 1000) == nil
      assert Delivery.mark(context.document, second * 1000 + 2000) != nil

      deliver(context.document, json("baseline", %{"revision" => 2}))
      deliver(context.document, json("baseline", %{"revision" => 3}))
      look()
      assert %{"active" => %{"revision" => 3}, "highest_revision" => 3} = report(context)
      assert [{:baseline, 1}, {:baseline, 3}] = revisions()

      # So it reads a file of that second again, and once more when the second has passed.
      :atomics.put(Process.get(:clock), 1, second * 1000)
      assert read?(context)
      advance(60 * @minute)
      assert read?(context)
      refute read?(context)
    end

    test "a file that is refused or removed changes nothing, and is read once", context do
      for {change, expected} <- [
            {fn -> deliver(context.document, "{}") end, refused("policy_malformed")},
            {fn -> File.rm!(context.document) end, missing()},
            {fn -> File.mkdir!(context.document) end, refused("document_unreadable")}
          ] do
        change.()
        look()
        assert outcome(context) == expected
        assert %{"active" => %{"revision" => 1}} = report(context)
        assert [%{revision: 1}] = stored()
        refute read?(context)

        # Only a file that could not be read may be another one without a change.
        tick()
        assert File.exists?(context.report) == (expected == refused("document_unreadable"))
      end

      File.rmdir!(context.document)
      deliver(context.document, json("baseline", %{"revision" => 2}))
      look()
      assert outcome(context) == active()
      assert [%{revision: 2}] = stored()
      assert Process.whereis(Store) == context.store
    end

    test "a file whose owner or mode was corrected is read again", context do
      deliver(context.document, json("baseline", %{"revision" => 2}))
      File.chmod!(context.document, 0o666)
      # The time of the change is what the correction moves, so it has to be another second.
      look()
      assert outcome(context) == refused("document_unreadable")
      tick()
      assert outcome(context) == refused("document_unreadable")
      seen = Delivery.mark(context.document, @now)
      File.chmod!(context.document, 0o640)
      File.touch!(context.document, 1_700_000_000)
      assert Delivery.mark(context.document, @now) != seen
      look()
      assert outcome(context) == active()
      assert [%{revision: 2}] = stored()
    end

    test "a file is read again once the disk answers, without anybody replacing it", context do
      deliver(context.document, json("baseline", %{"revision" => 2}))
      release = hang_store(context)
      look()
      assert outcome(context) == refused("document_unreadable")
      assert %{"active" => %{"revision" => 1}} = report(context)
      tick()
      assert outcome(context) == refused("document_unreadable")

      release.()
      # The file is the same one, so a look does not read it.
      refute read?(context)
      tick()
      assert outcome(context) == active()
      assert [%{revision: 2}] = stored()
      assert length(entries()) == 2

      # That is the end of it.
      :ok = Delivery.remove(context.report)
      tick()
      refute File.exists?(context.report)
    end

    test "a new file is read at once while a reader still waits for the one before", context do
      deliver(context.document, json("baseline", %{"revision" => 2}))
      release = hang_store(context)
      look()
      assert outcome(context) == refused("document_unreadable")

      deliver(context.document, json("baseline", %{"revision" => 3}))
      look()
      assert outcome(context) == active()
      assert [%{revision: 3}] = stored()
      release.()
    end

    test "a file that the disk gives again is no refresh", context do
      grant_as_owner(%{"expires_at" => @now + 10 * @minute})
      advance(11 * @minute)
      tick()
      advance(-5 * @minute)
      assert {:error, :clock_unreliable} = Store.current()
      count = length(entries())

      # Another file with the same content, which the store cannot read at first.
      deliver(context.document, json("baseline"))
      release = hang_store(context)
      look()
      assert outcome(context) == refused("document_unreadable")
      release.()
      tick()
      assert outcome(context) == active()
      assert {:error, :clock_unreliable} = Store.current()
      assert length(entries()) == count
    end

    test "a file is read again also while no policy can be opened", context do
      release = hang_store(context)
      Keys.put({:error, :no_seed})
      :sys.get_state(Store)
      assert outcome(context) == refused("document_unreadable")
      release.()
      tick()
      assert outcome(context) == refused("policy_host_unknown")
    end

    test "a document that is too early is taken when its time has come", context do
      from = @now + 10 * @minute
      deliver(context.document, json("baseline", %{"revision" => 2, "not_before" => from}))
      look()
      assert outcome(context) == refused("policy_not_valid")
      refute read?(context)

      advance(10 * @minute - 1)
      refute read?(context)
      advance(1)
      assert read?(context)
      assert outcome(context) == active()
      assert [%{revision: 2}] = stored()
      refute read?(context)
    end

    test "the time of a document that is gone brings no look", context do
      from = @now + 10 * @minute
      deliver(context.document, json("baseline", %{"revision" => 2, "not_before" => from}))
      look()
      File.rm!(context.document)
      look()
      assert outcome(context) == missing()
      advance(10 * @minute)
      refute read?(context)
    end

    test "a file that is replaced at any moment of a look is found", context do
      # The store asks for the time at several points of a look. One of them, each in its
      # own round, replaces the file. The spaces give each file a size of its own.
      swap = :atomics.new(1, signed: true)
      %{document: path} = context

      clock = fn ->
        if self() == Process.whereis(Store) and :atomics.sub_get(swap, 1, 1) == 0 do
          revision = path |> File.read!() |> Jason.decode!() |> Map.fetch!("revision")
          deliver(path, String.duplicate(" ", revision) <> next(revision))
        end

        @now
      end

      restart(options(context, :baseline, clock: clock))

      for call <- 1..12 do
        revision = 2 * call
        deliver(path, String.duplicate(" ", revision - 1) <> next(revision - 1))
        :atomics.put(swap, 1, call)
        look()
        replaced? = :atomics.get(swap, 1) <= 0
        :atomics.put(swap, 1, 0)
        look()

        assert report(context)["active"]["revision"] ==
                 if(replaced?, do: revision + 1, else: revision)

        assert replaced? or call > 3
      end
    end

    defp next(revision), do: json("baseline", %{"revision" => revision + 1})

    test "an expired document is not looked at again", context do
      window = %{"not_before" => @now - 2 * @minute, "expires_at" => @now - @minute}
      deliver(context.document, json("baseline", Map.put(window, "revision", 2)))
      look()
      assert outcome(context) == refused("policy_not_valid")
      refute read?(context)
      advance(@minute)
      refute read?(context)
    end

    test "a stop because of the clock stays with the same content in a new file", context do
      grant_as_owner(%{"expires_at" => @now + 10 * @minute})
      advance(11 * @minute)
      tick()
      advance(-5 * @minute)
      assert {:error, :clock_unreliable} = Store.current()
      deliver(context.document, json("baseline"))
      assert read?(context)
      assert outcome(context) == active()
      assert {:error, :clock_unreliable} = Store.current()

      deliver(context.document, json("baseline", %{"revision" => 2}))
      look()
      assert {:allow, _} = decide()
    end

    test "a file is found also while no policy can be opened", context do
      Keys.put({:error, :no_seed})
      :sys.get_state(Store)
      File.rm!(context.document)
      look()
      assert outcome(context) == missing()
      deliver(context.document, json("baseline", %{"revision" => 2}))
      look()
      assert outcome(context) == refused("policy_host_unknown")
      host(context.seed, @host)
      :sys.get_state(Store)
      assert outcome(context) == active()
    end
  end

  describe "the report" do
    test "of an active document", context do
      deliver(context.document, line("baseline", %{"revision" => 1_798_588_800}))
      start(options(context))
      assert report(context) == fixture("active")
    end

    test "of a refused one names what is in force and the highest revision", context do
      deliver(
        context.document,
        line("baseline", %{"revision" => 1_798_675_200, "owners" => ["one"]})
      )

      start(options(context))
      deliver(context.document, line("baseline", %{"revision" => 1_798_588_800}))
      restart(options(context))
      assert report(context) == fixture("refused")
    end

    test "of one that cannot be read", context do
      deliver(context.document, line("baseline"))
      File.chmod!(context.document, 0o666)
      start(options(context))
      assert report(context) == fixture("refused-unreadable")
    end

    test "without a usable seed", context do
      deliver(context.document, line("baseline"))
      Keys.put({:error, :no_seed})
      start(options(context))
      assert report(context) == fixture("refused-host-unknown")
    end

    test "of a missing one, first without and then with a stored policy", context do
      start(options(context, :standalone))
      assert report(context) == fixture("missing")
      deliver(context.document, line("standalone", %{"revision" => 1_798_588_800}))
      restart(options(context, :standalone))
      File.rm!(context.document)
      restart(options(context, :standalone))
      assert report(context) == fixture("missing-with-policy")
    end

    test "calls the stored document active, also when it does not count any more", context do
      deliver(context.document, json("baseline", %{"expires_at" => @now + @minute}))
      start(options(context))
      grant_as_owner(%{})
      assert {:allow, _} = decide()

      advance(2 * @minute)
      restart(options(context))
      # It is no statement about the policy. The policy itself says that it has expired.
      assert outcome(context) == active()
      assert {:error, :policy_not_valid} = Store.current()
      assert {:ok, %{policy: {:error, :policy_not_valid}}} = Store.snapshot()
    end

    test "changes with the active document", context do
      deliver(context.document, json("baseline"))
      start(options(context))
      assert {:ok, :activated} = Store.activate(json("baseline", %{"revision" => 2}))
      assert %{"active" => %{"revision" => 2}, "highest_revision" => 2} = report(context)
      # The file is the older one now.
      assert outcome(context) == refused("policy_older")
    end

    test "is replaced in one step, for root and ExOS only", context do
      deliver(context.document, json("baseline"))
      start(options(context))
      assert band(File.stat!(context.report).mode, 0o7777) == 0o600
      before = File.read!(context.report)
      {:ok, reader} = :file.open(context.report, [:raw, :read, :binary])

      # A draft that an earlier run left, longer than the new one and open to everybody.
      File.write!(context.report <> ".new", String.duplicate("x", 100_000))
      assert {:ok, :activated} = Store.activate(json("baseline", %{"revision" => 2}))
      assert %{"active" => %{"revision" => 2}} = report(context)
      assert band(File.stat!(context.report).mode, 0o7777) == 0o600
      refute File.exists?(context.report <> ".new")

      # Whoever was reading still has the complete earlier report.
      assert {:ok, ^before} = :file.read(reader, 100_000)
      :ok = :file.close(reader)
    end

    test "is never from an earlier run, and stops nothing if it cannot be written", context do
      File.write!(context.report, "an earlier run")
      # The draft cannot be made.
      File.mkdir_p!(context.report <> ".new/taken")
      deliver(context.document, json("baseline"))
      log = capture_log(fn -> start(options(context)) end)
      assert log =~ "The policy report cannot be written"
      refute File.exists?(context.report)
      assert [%{revision: 1}] = stored()

      nowhere = Path.join(context.tmp_dir, "nowhere/policy.json")
      log = capture_log(fn -> restart(options(context, :baseline, report: nowhere)) end)
      assert log =~ "The policy report cannot be written (:enoent)"
      assert [%{revision: 1}] = stored()
    end

    test "and the log name no project, image or principal", context do
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)

      marked =
        json("baseline", %{
          "owners" => ["marked-owner"],
          "grants" => [
            grant(%{
              "namespaces" => ["marked-project"],
              "principals" => ["agent:marked"],
              "images" => [String.duplicate("beef", 16)]
            })
          ],
          "approvers" => [],
          "operator_readers" => []
        })

      log =
        capture_log([level: :debug], fn ->
          Logger.configure(level: :debug)

          for bytes <- [
                marked,
                marked <> "}",
                String.replace(marked, ~s("revision":1), ~s("revision":0))
              ] do
            deliver(context.document, bytes)
            restart(options(context))
            for mark <- ["marked", "beefbeef"], do: refute(File.read!(context.report) =~ mark)
          end

          refuse_entries()
          deliver(context.document, String.replace(marked, ~s("revision":1), ~s("revision":2)))
          restart(options(context))
          assert outcome(context) == refused("policy_unavailable")
          Logger.configure(level: level)
        end)

      assert log =~ "The delivered policy document is active"
      assert log =~ "The delivered policy document is refused (policy_malformed)"
      # Four letters would also be in one of its random hashes now and then.
      for mark <- ["marked", "beefbeef"], do: refute(log =~ mark)
    end
  end
end
