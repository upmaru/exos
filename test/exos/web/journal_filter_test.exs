defmodule ExOS.Web.JournalFilterTest do
  @moduledoc "The journal, the feed and the executions of one namespace, over the signed gateway API."
  use ExOS.ConnCase

  import ExOS.JournalFixtures

  alias ExOS.{Admission, Executions, Journal, Repo, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approvals, Audit}
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Checkpoint, Replay}

  @routes ~w(/journal /activity /executions)
  @operator ["journal.read"]
  @agent ["executions.read"]

  setup do
    previous = for k <- [Audit, Approvals, Executions], do: {k, Application.fetch_env(:exos, k)}
    {public, key} = keypair()
    :ok = Keys.put(%{seed(public) | targets: [host_id(), "pi"]})

    on_exit(fn ->
      Keys.put({:error, :no_seed})

      Enum.each(previous, fn
        {k, {:ok, value}} -> Application.put_env(:exos, k, value)
        {k, :error} -> Application.delete_env(:exos, k)
      end)
    end)

    both = [host_id(), "pi"]
    Application.put_env(:exos, Audit, Map.new(both, &{{"macus", "owner", &1}, @operator}))
    own = %{read_own: true}
    names = for name <- ["agent", "other"], target <- both, do: {{"macus", name, target}, own}
    Application.put_env(:exos, Executions, Map.new(names))
    {:ok, key: key}
  end

  defp read(key, name, path, target \\ host_id()) do
    signed =
      %{
        "host" => "macus.internal",
        "method" => "GET",
        "path" => path,
        "principal" => name,
        "target" => target,
        "api_version" => "1",
        "scopes" => if(name == "owner", do: @operator, else: @agent),
        "headers_sha256" => Headers.sha256([])
      }
      |> claims()
      |> signed_request(key, [])

    {:ok, admitted} = Admission.admit(signed)

    build_conn()
    |> Map.put(:host, "macus.internal")
    |> put_req_header("exos-assertion", signed.assertion)
    |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
    |> put_req_header("content-length", "0")
    |> get(path)
  end

  defp page(key, name, path, target \\ host_id()),
    do: json_response(read(key, name, path, target), 200)

  # All pages, and how many there were. `field` is where the items are.
  defp pages(key, name, path, field, after_ \\ 0) do
    page = page(key, name, "#{path}&after=#{after_}")
    assert page["filtered"]
    assert page["after"] >= after_

    if page["more"] do
      {rest, count} = pages(key, name, path, field, page["after"])
      {page[field] ++ rest, count + 1}
    else
      {page[field], 1}
    end
  end

  defp rebuild, do: {:ok, _} = Replay.rebuild()

  defp of_event(events), do: events |> Enum.map(& &1["payload"]["execution_id"]) |> Enum.uniq()
  defp of_page(page), do: page["executions"] |> Enum.map(& &1["execution_id"]) |> Enum.sort()

  describe "an operator" do
    test "gets the entries of one namespace, of none, or none at all", %{key: key} do
      web = execution_in("agent", "web")
      builds = execution_in("other", "builds")
      none = execution_in("agent", nil)
      waiting = execution_in("agent", "web", :waits)
      append_in("owner", "web", "policy", %{"event" => "namespace_opened"})
      rebuild()

      for {value, namespace, ids} <- [
            {"web", "web", [web, waiting]},
            {"builds", "builds", [builds]},
            {"-", nil, [none]},
            {"unknown", "unknown", []}
          ] do
        journal = page(key, "owner", "/journal?namespace=#{value}")
        assert journal["filtered"] == true
        assert Enum.all?(journal["entries"], &(&1["namespace"] == namespace))

        found =
          for %{"metadata" => %{"execution_id" => id}} <- journal["entries"], uniq: true, do: id

        assert found == ids

        # Nothing of it is missing.
        all = page(key, "owner", "/journal")
        refute is_map_key(all, "filtered")
        last = List.last(journal["entries"])["sequence"] || 0
        kept = &(&1["namespace"] == namespace and &1["sequence"] <= last)
        assert Enum.filter(all["entries"], kept) == journal["entries"]

        activity = page(key, "owner", "/activity?namespace=#{value}")
        assert activity["filtered"] == true
        assert of_event(activity["events"]) == ids

        snapshot = page(key, "owner", "/executions?namespace=#{value}")
        assert snapshot["filtered"] == true
        assert of_page(snapshot) == Enum.sort(ids)
        pending = for a <- snapshot["approvals"], do: a["approval_id"]
        assert pending == if(value == "web", do: [waiting], else: [])
      end

      for path <- ["/activity", "/executions"],
          do: refute(is_map_key(page(key, "owner", path), "filtered"))

      # Also what belongs to no execution.
      policy = &(&1["kind"] == "policy" and &1["namespace"] == "web")
      assert Enum.any?(page(key, "owner", "/journal?namespace=web")["entries"], policy)
    end

    test "gets no answer to a filter that is not valid", %{key: key} do
      long = String.duplicate("a", 256)
      values = ["", "--", "-web", "a/b", "a%2Fb", "a:b", long]
      filters = for v <- values, do: "namespace=" <> v
      # A target alone filters nothing, and only the signed one is there to ask for.
      targets = ["target=pi", "namespace=web&target=pi", "namespace=-&target="]

      for route <- @routes, query <- filters ++ targets do
        assert %{"code" => "invalid_request"} = refused(key, "#{route}?#{query}")
      end

      for route <- @routes,
          query <- ["namespace=web&namespace=web", "namespace", "namespace=web&more=1", "&"] do
        assert %{"code" => "invalid_cursor"} = refused(key, "#{route}?#{query}")
      end

      # One execution has one namespace, so its events take no filter.
      path = "/executions/#{UUIDv7.generate()}/events?namespace=web"
      assert %{"code" => "invalid_cursor"} = refused(key, path)
      assert %{"code" => "invalid_cursor"} = refused(key, "/executions?after=1&namespace=web")
    end

    defp refused(key, path), do: json_response(read(key, "owner", path), 400)["error"]

    test "never gets the same name of another target", %{key: key} do
      here = execution_in("agent", "web")
      there = execution_in("agent", "web", :ends, "pi")
      rebuild()

      for {target, id} <- [{host_id(), here}, {"pi", there}], more <- ["", "&target=#{target}"] do
        query = "?namespace=web" <> more
        entries = page(key, "owner", "/journal" <> query, target)["entries"]
        assert [_, _, _] = entries
        assert Enum.all?(entries, &(&1["target"] == target))
        assert of_event(page(key, "owner", "/activity" <> query, target)["events"]) == [id]
        assert of_page(page(key, "owner", "/executions" <> query, target)) == [id]
      end
    end

    test "on the host also gets what has no target, in the order of the journal", %{key: key} do
      host = append_in("agent", nil, "refusal", %{"n" => 0}).sequence
      web = append_in("agent", "web", "refusal", %{}).sequence
      there = append_in("agent", nil, "refusal", %{}, "pi").sequence
      for _ <- 1..70, do: append_in("agent", nil, "refusal", %{}, "pi")

      none =
        for n <- 1..150 do
          target = if rem(n, 3) == 0, do: host_id()
          append_in("agent", nil, "refusal", %{"n" => n}, target).sequence
        end

      {entries, count} = pages(key, "owner", "/journal?namespace=-", "entries")
      assert for(%{"metadata" => %{"n" => _}} = e <- entries, do: e["sequence"]) == [host | none]
      assert Enum.all?(entries, &(&1["namespace"] == nil and &1["target"] in [nil, host_id()]))
      assert count == 3

      # The same as without a filter, but for what the filter is there to leave out.
      whole = page(key, "owner", "/journal")
      kept = Enum.reject(whole["entries"], &(&1["sequence"] == web))
      assert Enum.take(entries, length(kept)) == kept

      assert [%{"sequence" => ^web}] = page(key, "owner", "/journal?namespace=web")["entries"]
      pi = page(key, "owner", "/journal?namespace=-", "pi")["entries"]
      assert %{"sequence" => ^there} = hd(pi)
      assert Enum.all?(pi, &(&1["target"] == "pi"))
    end

    test "skips a long run of other namespaces and reads a long one in pages", %{key: key} do
      first = append_in("agent", "web", "refusal", %{"n" => 0}).sequence
      for n <- 1..150, do: append_in("agent", "builds", "refusal", %{"n" => n})
      last = append_in("agent", "web", "refusal", %{"n" => 0}).sequence

      assert %{"entries" => [a, b], "more" => false} =
               page(key, "owner", "/journal?namespace=web")

      assert [a["sequence"], b["sequence"]] == [first, last]

      # A cursor counts in the whole journal, so one from an unfiltered page goes on here.
      %{"after" => cursor, "more" => true} = page(key, "owner", "/journal")
      assert cursor in first..last
      assert %{"entries" => [^b]} = page(key, "owner", "/journal?after=#{cursor}&namespace=web")
      assert %{"entries" => [^b]} = page(key, "owner", "/journal?namespace=web&after=#{cursor}")

      {builds, count} = pages(key, "owner", "/journal?namespace=builds", "entries")
      assert Enum.map(builds, & &1["metadata"]["n"]) == Enum.to_list(1..150)
      assert count == 3
    end

    test "keeps the filter on every page of a snapshot", %{key: key} do
      ids =
        for n <- 1..80,
            do: {execution_in("agent", if(rem(n, 2) == 0, do: "web", else: "builds")), n}

      rebuild()
      first = page(key, "owner", "/executions?namespace=web")
      assert %{"next" => next, "filtered" => true} = first
      second = page(key, "owner", "/executions?next=" <> next)
      assert %{"next" => nil, "filtered" => true} = second
      web = for {id, n} <- ids, rem(n, 2) == 0, do: id
      assert Enum.sort(of_page(first) ++ of_page(second)) == Enum.sort(web)
    end

    test "still learns that entries were removed", %{key: key} do
      execution_in("agent", "web")
      through = tip()
      kept = execution_in("agent", "web")
      rebuild()
      expire_claims()
      cut!(host_id(), keypair(), key, through)

      page = page(key, "owner", "/journal?namespace=web")
      assert %{"pruned_through" => ^through, "entries" => [_, _, _] = entries} = page
      assert Enum.all?(entries, &(&1["metadata"]["execution_id"] == kept))
      later = page(key, "owner", "/journal?namespace=web&after=#{through}")
      assert later["entries"] == entries
      refute is_map_key(later, "pruned_through")

      assert %{"error" => error} =
               json_response(read(key, "owner", "/activity?namespace=web"), 410)

      assert error["pruned_through"] == through
    end
  end

  describe "an agent" do
    test "gets only its own entries, also in a long journal", %{key: key} do
      own = execution_in("agent", "web")
      for _ <- 1..30, do: execution_in("other", "web")
      last = execution_in("agent", "web")
      execution_in("agent", "builds")
      rebuild()

      {entries, count} = pages(key, "agent", "/journal?namespace=web", "entries")
      assert Enum.uniq(for e <- entries, do: e["metadata"]["execution_id"]) == [own, last]
      assert Enum.all?(entries, &(&1["principal"] == "agent"))
      assert count > 1
      {events, _} = pages(key, "agent", "/activity?namespace=web", "events")
      assert of_event(events) == [own, last]
      assert of_page(page(key, "agent", "/executions?namespace=web")) == Enum.sort([own, last])
    end

    test "gets nothing without a target, also on the host", %{key: key} do
      own = execution_in("agent", nil)
      append_in("agent", nil, "refusal", %{"execution_id" => own}, nil)
      rebuild()
      entries = page(key, "agent", "/journal?namespace=-")["entries"]
      assert [_ | _] = entries
      assert Enum.all?(entries, &(&1["target"] == host_id()))
    end

    test "cannot tell a namespace of others from one that does not exist", %{key: key} do
      for _ <- 1..40, do: execution_in("other", "secret")
      rebuild()

      for path <- ["/journal", "/activity"] do
        [real, unknown] =
          for name <- ["secret", "unknown"],
              do: page(key, "agent", "#{path}?namespace=#{name}")

        assert real == unknown
        assert %{"after" => 64, "more" => true} = real
      end

      for name <- ["secret", "unknown"] do
        snapshot = page(key, "agent", "/executions?namespace=#{name}")
        assert %{"approvals" => [], "executions" => [], "next" => nil} = snapshot
      end
    end

    test "that may approve something cannot tell it either" do
      for _ <- 1..40, do: execution_in("other", "secret", :waits)
      rebuild()
      grant = %{permissions: ["approvals.decide"], resources: %{"profile" => "alpha"}}
      operation = {"macus", "agent", host_id(), "thing", "1"}
      Application.put_env(:exos, Approvals, %{operation => [grant]})

      a = %{gateway: "macus", principal: "agent", target: host_id(), api_version: "1"}
      a = Map.merge(a, %{generation: nil, scopes: ["approvals.decide", "executions.read"]})

      [real, unknown] =
        for name <- ["secret", "unknown"] do
          {:ok, filter} = Journal.Filter.new(name, nil)
          {:ok, page} = Executions.Snapshot.page(a, filter)
          Map.update!(page, :next, &is_binary/1)
        end

      assert real == unknown
      assert %{approvals: [], executions: [], next: true} = real
    end
  end

  test "a filtered page is no proof, whatever is in it" do
    {public, key} = keypair()
    append_in("agent", "web", "refusal", %{})
    {:ok, checkpoint} = Checkpoint.issue(host_id(), key)
    a = %{gateway: "macus", principal: "owner", target: host_id(), scopes: @operator}
    {:ok, whole} = Journal.Reader.page(a, 0)
    page = whole |> Map.new(fn {name, value} -> {to_string(name), value} end)
    filtered = Map.put(page, "filtered", true)
    advance = &Checkpoint.advance(host_id(), public, nil, checkpoint, &1)
    assert advance.(page) == :ok
    assert advance.(filtered) == {:error, :incomplete_proof}
    assert advance.(%{}) == {:error, :invalid_proof}

    verify = &Checkpoint.verify_cut(host_id(), public, checkpoint, nil, %{}, &1)
    assert verify.(filtered) == {:error, :incomplete_proof}
    assert verify.(page) == {:error, :invalid_manifest}

    # Without the mark, the gaps show.
    {:ok, filter} = Journal.Filter.new("web", nil)
    {:ok, %{entries: [_] = entries, filtered: true}} = Journal.Reader.page(a, 0, filter)
    assert advance.(entries) == {:error, :incomplete_proof}
  end

  test "the database answers a filter from the index", %{key: key} do
    execution_in("agent", "web")
    rebuild()
    test = self()

    :ok =
      :telemetry.attach(
        "filter-queries",
        Repo.config()[:telemetry_prefix] ++ [:query],
        fn _, _, %{query: query, params: params}, _ -> send(test, {:query, query, params}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach("filter-queries") end)
    for name <- ["web", "-"], do: page(key, "owner", "/journal?namespace=#{name}")
    :telemetry.detach("filter-queries")
    queries = queries()
    # For each: where the page ends, and its entries. For none also those without a target.
    assert length(queries) == 6

    for {query, params} <- queries do
      plan = inspect(Repo.query!("EXPLAIN QUERY PLAN " <> query, params).rows)
      index = "journal_entries_target_namespace_sequence_index"

      assert plan =~
               ~r/USING (COVERING )?INDEX #{index} \(target=\? AND namespace=\? AND sequence>/

      refute plan =~ "TEMP B-TREE"
    end
  end

  defp queries do
    receive do
      {:query, query, params} ->
        if query =~ ~s("namespace") and query =~ ~r/WHERE.*"namespace"/s,
          do: [{query, params} | queries()],
          else: queries()
    after
      0 -> []
    end
  end
end
