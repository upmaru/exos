defmodule ExOS.Journal.RoutedTest do
  # The records are what a provider sends on /provider/observe. Core has no connection yet,
  # so they come from here.
  use ExOS.DataCase

  import ExOS.JournalFixtures, only: [cut!: 4, expire_claims: 0, tip: 0]
  import ExUnit.CaptureLog

  alias ExOS.Admission
  alias ExOS.Capability.Audit
  alias ExOS.Crypto.Seal
  alias ExOS.Executions.Events
  alias ExOS.Gateway.Keys
  alias ExOS.Journal
  alias ExOS.Journal.{Content, Cut, Entry, Replay, Routed, Writer}
  alias ExOS.{SealReader, UUIDv7}

  @docker %{id: "exos-containers-gateway", label: "docker"}
  @incus %{id: "exos-incus-gateway", label: "incus"}
  @limit 65_536
  @ended 1_800_000_000_000

  setup do
    {public, private} = keypair()
    seed = seed(public)
    :ok = Keys.put(seed)
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    {:ok, private: private, seed: seed}
  end

  defp admit(%{private: private, seed: seed}, method \\ "POST", host \\ "docker") do
    path = "/v1.51/containers/create"
    claims = claims(%{"method" => method, "path" => path, "host" => "#{host}.macus.internal"})
    {:ok, admitted} = Admission.admit(signed_request(claims, private), seed: seed)
    admitted.journal_sequence
  end

  defp upload(%{private: private, seed: seed}) do
    claims =
      claims(%{"method" => "POST", "path" => "/images/load", "body" => %{"streamed" => true}})

    claims = Map.put(claims, "host", "docker.macus.internal")
    options = [seed: seed, streamed_bodies: true]
    {:ok, admitted} = Admission.admit(signed_request(claims, private), options)
    admitted.journal_sequence
  end

  defp outcome(sequence, overrides \\ %{}) do
    record = %{"type" => "outcome", "id" => 1, "sequence" => sequence}
    record = Map.merge(record, %{"status" => 201, "resource" => "4f1c", "ended_at" => @ended})
    Map.merge(record, overrides)
  end

  defp stream(sequence, "opened"),
    do: stream(sequence, %{"event" => "opened", "kind" => "transfer"})

  defp stream(sequence, "closed") do
    stream(sequence, %{
      "event" => "closed",
      "reason" => "client_closed",
      "received" => %{"length" => 12},
      "sent" => %{"length" => @limit + 1, "sha256" => sha256("sent")}
    })
  end

  defp stream(sequence, %{} = fields),
    do: Map.merge(%{"type" => "stream", "id" => 1, "sequence" => sequence, "at" => 1}, fields)

  defp part(sequence, number, part),
    do: stream(sequence, %{"event" => "content", "number" => number, "part" => part})

  defp gap(overrides \\ %{}) do
    gap = %{"type" => "gap", "id" => 9, "first_sequence" => 3, "last_sequence" => 8}
    gap |> Map.merge(%{"count" => 4, "ended_at" => @ended}) |> Map.merge(overrides)
  end

  # What the provider does with a body that it keeps.
  defp sealed(text, reader \\ elem(reader(), 0)) do
    id = UUIDv7.generate()
    {:ok, sealed} = Seal.seal(reader, Content.context(host_id(), id), text)
    content = %{"id" => id, "key_id" => sha256(reader), "sealed" => sealed}
    %{"length" => byte_size(text), "content" => content}
  end

  defp rotated(seed) do
    {public, _} = SealReader.keypair()
    %{seed | reader: %{seed.reader | public_key: public, key_id: sha256(public)}}
  end

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp entries(kind), do: Repo.all(from e in Entry, where: e.kind == ^kind, order_by: e.sequence)
  defp metadata(kind), do: Enum.map(entries(kind), &Journal.metadata/1)
  defp count, do: Repo.aggregate(Entry, :count)
  defp gaps, do: metadata("journal")

  defp stored do
    tables = Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows

    Enum.map_join(List.flatten(tables), fn table ->
      Repo.query!("SELECT * FROM \"#{table}\"").rows
      |> inspect(limit: :infinity, printable_limit: :infinity)
    end)
  end

  describe "an outcome" do
    test "names its admission, status and resource", context do
      sequence = admit(context)
      assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence))

      assert [entry] = entries("routed_outcome")
      assert %{principal: "owner", gateway: "macus", content_sha256: nil} = entry
      assert entry.target == host_id()

      assert Journal.metadata(entry) == %{
               "admission_sequence" => sequence,
               "provider" => "exos-containers-gateway",
               "status" => 201,
               "resource" => "4f1c",
               "ended_at" => @ended,
               "namespace_unknown" => true
             }

      # Nobody reads the project out of a request to the provider's own API.
      assert %{namespace: nil} = entry
      assert %{"namespace_unknown" => true} = hd(metadata("routed_request"))

      assert {:ok, _} = Journal.verify_chain()
    end

    # The admission has no length and no digest then, and the outcome brings both.
    test "belongs to an upload in the same way", context do
      large = %{"length" => @limit + 1, "sha256" => sha256("upload")}

      for {request, kept} <- [{large, large}, {sealed("small"), %{"length" => 5}}] do
        sequence = upload(context)

        assert {:ok, :recorded} =
                 Routed.record(@docker, outcome(sequence, %{"request" => request}))

        assert %{"admission_sequence" => ^sequence} = last = List.last(metadata("routed_outcome"))
        assert last["request"] == kept
      end

      assert {:ok, _} = Journal.verify_chain()
    end

    # What the provider kit will report when it refuses a body, or when the body never ends.
    test "can name an upload whose body was not taken", context do
      for status <- [403, 503, nil] do
        sequence = upload(context)
        record = outcome(sequence, %{"status" => status, "resource" => nil})
        assert {:ok, :recorded} = Routed.record(@docker, record)
        assert {:ok, :known} = Routed.record(@docker, outcome(sequence))

        expected = %{"admission_sequence" => sequence, "provider" => @docker.id}
        expected = Map.merge(expected, %{"ended_at" => @ended, "namespace_unknown" => true})
        expected = if status, do: Map.put(expected, "status", status), else: expected
        assert List.last(metadata("routed_outcome")) == expected
      end

      assert gaps() == []
      assert {:ok, _} = Journal.verify_chain()
    end

    test "says nothing about a status or resource that there was not", context do
      sequence = admit(context)
      record = outcome(sequence, %{"status" => nil, "resource" => nil})
      assert {:ok, :recorded} = Routed.record(@docker, record)
      assert [metadata] = metadata("routed_outcome")
      keys = ["admission_sequence", "ended_at", "namespace_unknown", "provider"]
      assert Map.keys(metadata) == keys
    end

    test "that repeats stores nothing, even if it differs", context do
      sequence = admit(context)
      record = outcome(sequence, %{"request" => sealed("body"), "response" => sealed("answer")})
      assert {:ok, :recorded} = Routed.record(@docker, record)
      before = count()

      assert {:ok, :known} = Routed.record(@docker, record)
      changed = outcome(sequence, %{"id" => 77, "status" => 500, "request" => sealed("other")})
      assert {:ok, :known} = Routed.record(@docker, changed)
      assert count() == before
      assert [%{"status" => 201}] = metadata("routed_outcome")
    end

    test "is kept when a provider numbers its records from 1 again", context do
      [first, second] = [admit(context), admit(context)]
      assert {:ok, :recorded} = Routed.record(@docker, outcome(first, %{"id" => 1}))
      assert {:ok, :recorded} = Routed.record(@docker, outcome(second, %{"id" => 1}))
      assert Enum.map(metadata("routed_outcome"), & &1["admission_sequence"]) == [first, second]
    end

    test "is refused twice by the database itself", context do
      sequence = admit(context)
      assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence))
      assert {:ok, :recorded} = Routed.record(@docker, stream(admit(context), "opened"))

      for entry <- [hd(entries("routed_outcome")), hd(entries("routed_stream"))] do
        attrs = %{kind: entry.kind, metadata: Journal.metadata(entry)}
        capture_log(fn -> assert {:error, :journal_unavailable} = Journal.append(attrs) end)

        # REPLACE would otherwise remove the stored entry without the delete trigger.
        assert_raise Exqlite.Error, ~r/append-only/, fn ->
          Repo.query!(
            """
            INSERT OR REPLACE INTO journal_entries
              (sequence, recorded_at, kind, metadata, previous_hash, entry_hash)
            SELECT 9999, recorded_at, kind, metadata, previous_hash, 'other'
            FROM journal_entries WHERE sequence = ?1
            """,
            [entry.sequence]
          )
        end
      end
    end
  end

  describe "a record that matches no admission" do
    test "of another provider is a gap", context do
      sequence = admit(context)
      assert {:ok, :gap} = Routed.record(@incus, outcome(sequence))
      assert entries("routed_outcome") == []

      assert gaps() == [
               %{
                 "event" => "routed_gap",
                 "provider" => "exos-incus-gateway",
                 "first_sequence" => sequence,
                 "last_sequence" => sequence,
                 "count" => 1,
                 "reason" => "other_provider"
               }
             ]

      # It does not use up the outcome of the provider that serves the host.
      assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence))
    end

    test "of an unknown sequence or another entry is a gap", context do
      sequence = admit(context)
      assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence))
      [%{sequence: other}] = entries("routed_outcome")

      for unknown <- [other, 9_999] do
        body = %{"request" => sealed("body")}
        assert {:ok, :gap} = Routed.record(@docker, outcome(unknown, body))
        assert {:ok, :known} = Routed.record(@docker, outcome(unknown, body))
        assert {:ok, :known} = Routed.record(@docker, stream(unknown, "closed"))
      end

      assert [%{"reason" => "unknown_admission"}, %{"reason" => "unknown_admission"}] = gaps()
      assert [_] = entries("routed_outcome")
      assert Repo.all(Content) == []
    end

    test "is a gap for a request to ExOS itself", %{private: private, seed: seed} do
      claims = claims(%{"host" => "macus.internal", "path" => "/journal"})
      {:ok, admitted} = Admission.admit(signed_request(claims, private), seed: seed)
      assert {:ok, :gap} = Routed.record(@docker, outcome(admitted.journal_sequence))
      assert entries("routed_outcome") == []
    end
  end

  test "a gap that the provider reports is stored once" do
    assert {:ok, :gap} = Routed.record(@docker, gap())
    assert {:ok, :known} = Routed.record(@docker, gap(%{"id" => 1}))

    assert [entry] = entries("journal")
    assert entry.principal == "system:exos"

    assert Journal.metadata(entry) == %{
             "event" => "routed_gap",
             "provider" => "exos-containers-gateway",
             "first_sequence" => 3,
             "last_sequence" => 8,
             "count" => 4,
             "reason" => "not_kept",
             "ended_at" => @ended
           }

    # Two gaps can cover the same range, and two providers too.
    assert {:ok, :gap} = Routed.record(@docker, gap(%{"ended_at" => @ended + 1}))
    assert {:ok, :gap} = Routed.record(@incus, gap())
    assert length(gaps()) == 3
  end

  describe "bodies" do
    test "are sealed content that names the admission", context do
      sequence = admit(context)
      # Another entry can come between an admission and its outcome.
      _ = admit(context)
      bodies = %{"request" => sealed("PASSWORD=hunter2"), "response" => sealed("{\"Id\":1}")}
      assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence, bodies))

      assert [request] = entries("request")
      assert [outcome] = entries("routed_outcome")
      assert outcome.sequence == request.sequence + 1
      assert %{principal: "owner", gateway: "macus", namespace: nil} = request
      assert Journal.metadata(request)["namespace_unknown"]
      assert open_content(request) == "PASSWORD=hunter2"
      assert open_content(outcome) == "{\"Id\":1}"

      assert %{"admission_sequence" => ^sequence} = Journal.metadata(request)
      assert %{"request" => request, "response" => response} = Journal.metadata(outcome)
      assert {request, response} == {%{"length" => 16}, %{"length" => 8}}
      assert {:ok, _} = Journal.verify_chain()
    end

    test "are content up to 64 KiB and a digest above it", context do
      full = String.duplicate("x", @limit)
      large = %{"length" => @limit + 1, "sha256" => sha256("large")}

      sequence = admit(context)
      bodies = %{"request" => sealed(full), "response" => large}
      assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence, bodies))
      assert [request] = entries("request")
      assert open_content(request) == full

      assert [%{"request" => %{"length" => @limit}, "response" => ^large}] =
               metadata("routed_outcome")

      sequence = admit(context)
      before = count()

      for name <- ["request", "response"],
          body <- [
            sealed(full <> "x"),
            %{"length" => @limit, "sha256" => sha256(full)},
            %{"length" => @limit + 1},
            %{"length" => 0, "sha256" => sha256("")}
          ] do
        assert {:error, :invalid_record} =
                 Routed.record(@docker, outcome(sequence, %{name => body}))
      end

      assert count() == before
    end

    test "of a read leave only the length of the answer", context do
      for method <- ~w(GET HEAD OPTIONS),
          response <- [
            sealed("s3cret"),
            %{"length" => @limit + 1, "sha256" => sha256("s3cret")},
            %{"length" => 123},
            %{"length" => @limit + 1}
          ] do
        sequence = admit(context, method)
        record = outcome(sequence, %{"response" => response})
        assert {:ok, :recorded} = Routed.record(@docker, record)
        length = response["length"]

        assert %{"response" => %{"length" => ^length} = kept} =
                 List.last(metadata("routed_outcome"))

        assert map_size(kept) == 1
      end

      assert Repo.all(Content) == []
    end

    test "of a change need more than a length", context do
      sequence = admit(context)
      before = count()
      record = outcome(sequence, %{"response" => %{"length" => 123}})
      assert {:error, :invalid_record} = Routed.record(@docker, record)
      assert count() == before

      # A request body is kept whatever the method.
      record = outcome(admit(context, "GET"), %{"request" => %{"length" => 123}})
      assert {:error, :invalid_record} = Routed.record(@docker, record)
      assert entries("routed_outcome") == []
    end

    test "that the provider could not keep say why", context do
      sequence = admit(context)
      missing = %{"length" => 9, "omitted" => "over_limit"}
      bodies = %{"request" => missing, "response" => %{"length" => 0}}
      assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence, bodies))

      assert [%{"request" => ^missing, "response" => %{"length" => 0}}] =
               metadata("routed_outcome")

      assert entries("request") == []
    end

    test "sealed to a key that is no longer current do not cost the outcome", context do
      seed = context.seed
      bodies = fn -> %{"request" => sealed("one"), "response" => sealed("three")} end

      for {current, reason} <- [
            {rotated(seed), "reader_key_changed"},
            {%{seed | reader: nil}, "reader_key_unavailable"}
          ] do
        :ok = Keys.put(seed)
        sequence = admit(context)
        record = outcome(sequence, bodies.())
        :ok = Keys.put(current)
        assert {:ok, :recorded} = Routed.record(@docker, record)
        assert %{"status" => 201} = metadata = List.last(metadata("routed_outcome"))
        assert metadata["request"] == %{"length" => 3, "omitted" => reason}
        assert metadata["response"] == %{"length" => 5, "omitted" => reason}
      end

      assert entries("request") == []
      assert Repo.all(Content) == []
    end

    test "are judged by the key at the time of the write", %{seed: seed} = context do
      sequence = admit(context)
      record = outcome(sequence, %{"request" => sealed("one")})
      report = fn -> Routed.record(@docker, record) end
      task = queue_dispatch(report, fn -> Keys.put(rotated(seed)) end)
      assert {:ok, :recorded} = Task.await(task)
      assert [%{"request" => %{"omitted" => "reader_key_changed"}}] = metadata("routed_outcome")
    end

    test "wait while the seed cannot be read", context do
      sequence = admit(context)
      record = outcome(sequence, %{"response" => sealed("one")})
      :ok = Keys.put({:error, :no_seed})
      before = count()
      assert {:error, :journal_unavailable} = Routed.record(@docker, record)
      assert count() == before

      :ok = Keys.put(context.seed)
      assert {:ok, :recorded} = Routed.record(@docker, record)
      assert open_content(hd(entries("routed_outcome"))) == "one"
    end

    test "leave with the outcome if it cannot be stored", context do
      sequence = admit(context)
      record = outcome(sequence, %{"request" => sealed("one")})
      before = count()

      # The request entry is written first.
      Repo.query!("""
      CREATE TEMP TRIGGER fail_outcome BEFORE INSERT ON main.journal_entries
      WHEN NEW.kind = 'routed_outcome' BEGIN SELECT RAISE(ABORT, 'no'); END
      """)

      capture_log(fn ->
        assert {:error, :journal_unavailable} = Routed.record(@docker, record)
      end)

      assert {count(), Repo.all(Content)} == {before, []}
      Repo.query!("DROP TRIGGER fail_outcome")
      assert {:ok, :recorded} = Routed.record(@docker, record)
    end

    test "with a content ID that was used before are refused", context do
      body = sealed("one")
      record = outcome(admit(context), %{"request" => body, "response" => body})
      assert {:error, :invalid_record} = Routed.record(@docker, record)

      assert {:ok, :recorded} =
               Routed.record(@docker, outcome(admit(context), %{"request" => body}))

      record = outcome(admit(context), %{"response" => body})
      assert {:error, :invalid_record} = Routed.record(@docker, record)
      assert [_] = Repo.all(Content)
    end
  end

  describe "an upgraded connection" do
    test "has one opening and one closing", context do
      sequence = admit(context, "GET")

      for event <- ["opened", "closed"] do
        assert {:ok, :recorded} = Routed.record(@docker, stream(sequence, event))
        assert {:ok, :known} = Routed.record(@docker, stream(sequence, event))
      end

      assert {:ok, :known} = Routed.record(@docker, stream(sequence, "opened"))
      base = %{"admission_sequence" => sequence, "provider" => @docker.id, "at" => 1}
      base = Map.put(base, "namespace_unknown", true)

      closed =
        Map.merge(base, %{
          "event" => "closed",
          "reason" => "client_closed",
          "received" => %{"length" => 12},
          "sent" => %{"length" => @limit + 1, "sha256" => sha256("sent")}
        })

      opened = Map.merge(base, %{"event" => "opened", "kind" => "transfer"})
      assert metadata("routed_stream") == [opened, closed]
    end

    test "opens with its request body, as an outcome has it", context do
      sequence = admit(context)
      opened = Map.put(stream(sequence, "opened"), "request", sealed("{\"Tty\":true}"))
      assert {:ok, :recorded} = Routed.record(@docker, opened)
      assert [request] = entries("request")
      assert open_content(request) == "{\"Tty\":true}"
      assert %{"admission_sequence" => ^sequence} = Journal.metadata(request)
      assert [%{"event" => "opened", "request" => %{"length" => 12}}] = metadata("routed_stream")
    end

    test "names its kind", context do
      for kind <- ~w(reports terminal transfer) do
        opened = stream(admit(context, "GET"), %{"event" => "opened", "kind" => kind})
        assert {:ok, :recorded} = Routed.record(@docker, opened)
        assert %{"kind" => ^kind} = List.last(metadata("routed_stream"))
      end

      before = count()

      for kind <- [nil, "shell", 1] do
        opened = stream(1, %{"event" => "opened", "kind" => kind})
        assert {:error, :invalid_record} = Routed.record(@docker, opened)
      end

      assert count() == before
    end

    test "has each part of a terminal once, by its number", context do
      [one, other] = [admit(context, "GET"), admit(context, "GET")]
      opened = stream(one, %{"event" => "opened", "kind" => "terminal"})
      assert {:ok, :recorded} = Routed.record(@docker, opened)

      for number <- [1, 2, 1024] do
        record = part(one, number, sealed("part #{number}"))
        assert {:ok, :recorded} = Routed.record(@docker, record)
        assert {:ok, :known} = Routed.record(@docker, record)
        # Another seal of the same part.
        again = part(one, number, sealed("part #{number}"))
        assert {:ok, :known} = Routed.record(@docker, again)
      end

      # The number belongs to the connection.
      assert {:ok, :recorded} = Routed.record(@docker, part(other, 1, sealed("other")))

      parts = Enum.filter(entries("routed_stream"), & &1.content_sha256)
      assert Enum.map(parts, &open_content/1) == ["part 1", "part 2", "part 1024", "other"]

      assert Map.delete(Journal.metadata(hd(parts)), "content") == %{
               "admission_sequence" => one,
               "provider" => @docker.id,
               "event" => "content",
               "at" => 1,
               "number" => 1,
               "namespace_unknown" => true,
               "part" => %{"length" => 6}
             }

      assert length(Repo.all(Content)) == 4
      assert {:ok, _} = Journal.verify_chain()
    end

    # The query comes first, so nothing else would notice a missing constraint.
    test "has each part once in the database too", context do
      sequence = admit(context, "GET")
      assert {:ok, :recorded} = Routed.record(@docker, part(sequence, 1, sealed("one")))
      [entry] = entries("routed_stream")
      attrs = %{kind: "routed_stream", metadata: Journal.metadata(entry)}
      assert {:error, _} = Journal.append(attrs)
      assert {:ok, _} = Journal.append(put_in(attrs, [:metadata, "number"], 2))
      assert length(entries("routed_stream")) == 2
    end

    test "has a part without its content if that cannot be kept", context do
      sequence = admit(context, "GET")
      record = part(sequence, 1, sealed("one"))
      :ok = Keys.put(rotated(context.seed))
      assert {:ok, :recorded} = Routed.record(@docker, record)
      omitted = %{"length" => 9, "omitted" => "over_limit"}
      assert {:ok, :recorded} = Routed.record(@docker, part(sequence, 2, omitted))

      assert [
               %{"number" => 1, "part" => %{"length" => 3, "omitted" => "reader_key_changed"}},
               two
             ] =
               metadata("routed_stream")

      assert two["part"] == omitted
      assert Repo.all(Content) == []
    end

    test "refuses a part that cannot be one", context do
      sequence = admit(context, "GET")
      before = count()
      good = part(sequence, 1, sealed("one"))

      for wrong <- [
            %{"number" => 0},
            %{"number" => 1025},
            %{"number" => nil},
            %{"number" => "1"},
            %{"part" => nil},
            %{"part" => %{"length" => 0}},
            %{"part" => %{"length" => @limit + 1, "sha256" => sha256("x")}},
            %{"part" => sealed(String.duplicate("x", @limit + 1))},
            %{"kind" => "terminal"}
          ] do
        assert {:error, :invalid_record} = Routed.record(@docker, Map.merge(good, wrong))
      end

      assert count() == before
    end

    test "closes with the bytes that are in no part, by reason", context do
      left_out = %{"over_limit" => 7, "not_stored" => 3}
      closed = stream(admit(context, "GET"), "closed")
      record = &Map.put(closed, "sent", %{"length" => 10, "left_out" => &1})
      before = count()

      for wrong <- [
            %{},
            nil,
            %{"over_limit" => 11},
            %{"over_limit" => 8, "not_stored" => 3},
            %{"over_limit" => 0},
            %{"over_limit" => "1"},
            %{"bored" => 1}
          ] do
        assert {:error, :invalid_record} = Routed.record(@docker, record.(wrong))
      end

      assert count() == before
      assert {:ok, :recorded} = Routed.record(@docker, record.(left_out))
      assert [%{"sent" => %{"length" => 10, "left_out" => ^left_out}}] = metadata("routed_stream")
    end

    test "excludes an outcome, and the other way round", context do
      [streamed, answered] = [admit(context, "GET"), admit(context, "GET")]
      assert {:ok, :recorded} = Routed.record(@docker, stream(streamed, "opened"))
      assert {:ok, :known} = Routed.record(@docker, outcome(streamed))
      assert {:ok, :recorded} = Routed.record(@docker, outcome(answered))
      assert {:ok, :known} = Routed.record(@docker, stream(answered, "opened"))
      assert {length(entries("routed_stream")), length(entries("routed_outcome"))} == {1, 1}
    end

    test "does not keep the journal from being cut, and then closes as a gap", context do
      sequence = admit(context, "GET")
      assert {:ok, :recorded} = Routed.record(@docker, stream(sequence, "opened"))
      expire_claims()
      host = keypair()
      cut!(host_id(), host, context.private, tip())
      assert Repo.get(Entry, sequence) == nil

      assert {:ok, :gap} = Routed.record(@docker, stream(sequence, "closed"))
      assert {:ok, :known} = Routed.record(@docker, stream(sequence, "closed"))
      assert %{"reason" => "unknown_admission", "first_sequence" => ^sequence} = List.last(gaps())
      assert entries("routed_stream") == []
      assert {:ok, _} = Replay.verify()

      # The gap names the removed admission, but does not hold back the next cut.
      assert {:ok, %{"sequence" => last}} = Cut.propose(host_id(), elem(host, 1), tip())
      assert last == tip()
    end

    test "has no digest of a transfer of at most 64 KiB", context do
      record = stream(admit(context, "GET"), "closed")

      for name <- ["received", "sent"],
          transfer <- [%{"length" => @limit, "sha256" => sha256("x")}, %{"length" => -1}, nil] do
        assert {:error, :invalid_record} = Routed.record(@docker, Map.put(record, name, transfer))
      end

      assert entries("routed_stream") == []
    end
  end

  test "a record that breaks the protocol stores nothing", context do
    sequence = admit(context)
    before = count()
    body = sealed("four")
    content = body["content"]
    [version, encapsulation, nonce, _] = String.split(content["sealed"], ".")

    bodies =
      [
        %{"length" => 4},
        %{"length" => 5, "content" => content},
        %{"length" => 4, "omitted" => "because"},
        %{"length" => 4, "content" => %{content | "id" => "1"}},
        %{"length" => 4, "content" => %{content | "id" => String.upcase(content["id"])}},
        %{"length" => 4, "content" => %{content | "key_id" => "k"}},
        %{"length" => 4, "content" => Map.put(content, "text", "four")},
        Map.put(body, "sha256", sha256("four")),
        "four"
      ] ++
        for envelope <- [
              nil,
              "four",
              Enum.join(["exos-seal/2", encapsulation, nonce, String.duplicate("A", 27)], "."),
              Enum.join([version, nonce, nonce, String.duplicate("A", 27)], "."),
              Enum.join([version, encapsulation, "AA", String.duplicate("A", 27)], "."),
              Enum.join([version, encapsulation, nonce, "AAAA"], "."),
              Enum.join([version, encapsulation, nonce, "f o u r"], ".")
            ],
            do: %{"length" => 4, "content" => %{content | "sealed" => envelope}}

    records =
      [
        nil,
        %{},
        %{"type" => "receipt"},
        outcome(0),
        outcome("1"),
        Map.delete(outcome(sequence), "ended_at"),
        gap(%{"first_sequence" => 9}),
        gap(%{"count" => 0}),
        gap(%{"text" => "x"}),
        Map.put(stream(sequence, "opened"), "event", "paused"),
        Map.put(stream(sequence, "opened"), "text", "x"),
        Map.put(stream(sequence, "closed"), "reason", "The password was hunter2")
      ] ++
        Enum.map(
          [
            %{"status" => 99},
            %{"status" => "201"},
            %{"resource" => "a b"},
            %{"resource" => String.duplicate("a", 257)},
            %{"ended_at" => -1},
            %{"text" => "x"}
          ],
          &outcome(sequence, &1)
        ) ++
        for(
          name <- ["request", "response"],
          body <- bodies,
          do: outcome(sequence, %{name => body})
        )

    for record <- records,
        do: assert({:error, :invalid_record} == Routed.record(@docker, record), inspect(record))

    assert count() == before
  end

  test "no body reaches metadata, the feed or a log", context do
    secret = "hidden-body-marker"
    Logger.put_process_level(self(), :debug)
    on_exit(fn -> Application.delete_env(:exos, Audit) end)
    Application.put_env(:exos, Audit, %{{"macus", "owner", host_id()} => ["journal.read"]})

    log =
      capture_log(fn ->
        sequence = admit(context)
        bodies = %{"request" => sealed(secret), "response" => sealed(secret)}
        assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence, bodies))
        assert {:ok, :gap} = Routed.record(@incus, outcome(sequence, bodies))
      end)

    for text <- [log, stored()],
        hidden <- [secret, sha256(secret), Base.encode64(secret)],
        do: refute(text =~ hidden)

    operator = %{gateway: "macus", principal: "owner", target: host_id()}
    operator = Map.merge(operator, %{scopes: ["journal.read"], api_version: "1", generation: nil})
    assert {:ok, page} = Events.page(operator, "activity:" <> host_id(), 0)
    assert %{events: [], more: false} = page
    assert page.after == count()
  end

  test "looks up admissions and gaps by index", context do
    sequence = admit(context)
    test = self()

    :telemetry.attach(
      "routed-queries",
      Repo.config()[:telemetry_prefix] ++ [:query],
      fn _, _, %{query: query, params: params}, _ -> send(test, {:query, query, params}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("routed-queries") end)
    assert {:ok, :recorded} = Routed.record(@docker, outcome(sequence))
    assert {:ok, :gap} = Routed.record(@docker, gap())
    start = %{"type" => "start", "id" => 1, "start" => "0123456789abcdef", "started_at" => 1}
    assert {:ok, :recorded} = Routed.record(@docker, start)
    :telemetry.detach("routed-queries")

    for {text, index} <- [
          {"routed_stream", "journal_routed"},
          {"routed_gap'", "journal_routed_gaps"},
          {"routed_start'", "journal_routed_starts"}
        ] do
      assert {query, params} = queried(text)
      plan = inspect(Repo.query!("EXPLAIN QUERY PLAN " <> query, params).rows)
      assert plan =~ ~r/USING (COVERING )?INDEX #{index} /
    end
  end

  defp queried(text) do
    receive do
      {:query, "SELECT" <> _ = query, params} ->
        if query =~ text, do: {query, params}, else: queried(text)

      {:query, _, _} ->
        queried(text)
    after
      0 -> nil
    end
  end

  test "is not acknowledged while the journal cannot be written", context do
    sequence = admit(context)
    pid = Process.whereis(Writer)
    :ok = Supervisor.terminate_child(ExOS.Supervisor, Writer)
    on_exit(fn -> Supervisor.restart_child(ExOS.Supervisor, Writer) end)
    refute Process.alive?(pid)
    assert {:error, :journal_unavailable} = Routed.record(@docker, outcome(sequence))
  end
end
