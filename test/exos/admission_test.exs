defmodule ExOS.AdmissionTest do
  use ExOS.DataCase

  alias ExOS.Admission
  alias ExOS.Admission.{Admitted, Error}
  alias ExOS.{Assertion, CanonicalJSON}
  alias ExOS.Assertion.Headers
  alias ExOS.Gateway.Keys
  alias ExOS.Journal
  alias ExOS.Journal.{AssertionUse, Content, Entry}
  alias ExOS.SealReader

  setup do
    {public, private} = keypair()
    seed = seed(public)
    # Content is sealed to the key of the provisioned seed.
    :ok = Keys.put(seed)
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    {:ok, private: private, seed: seed}
  end

  defp admit(request, seed, opts \\ []),
    do: Admission.admit(request, Keyword.put(opts, :seed, seed))

  defp refused(result) do
    assert {:error, %Error{} = error} = result
    error
  end

  defp sha256(value), do: Base.encode16(:crypto.hash(:sha256, value), case: :lower)

  defp stored do
    tables =
      Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows |> List.flatten()

    Enum.map_join(tables, fn table ->
      Repo.query!("SELECT * FROM \"#{table}\"").rows
      |> inspect(limit: :infinity, printable_limit: :infinity)
    end)
  end

  defp entries(kind), do: Repo.all(from(e in Entry, where: e.kind == ^kind, order_by: e.sequence))

  describe "admitted requests" do
    test "an owner's docker ps is journaled before it is admitted", %{
      private: private,
      seed: seed
    } do
      claims = claims()

      assert {:ok,
              %Admitted{journal_sequence: sequence, route: {:provider, "docker", "docker.engine"}} =
                admitted} =
               admit(signed_request(claims, private), seed)

      assert admitted.assertion.principal == "owner"
      assert [%Entry{sequence: ^sequence} = entry] = entries("routed_request")
      assert entry.principal == "owner"
      assert entry.gateway == "macus"
      assert entry.target == host_id()

      assert %{
               "assertion_id" => id,
               "method" => "GET",
               "host" => "docker.macus.internal",
               "path" => "/containers/json",
               "route" => "docker",
               "body" => %{"length" => 0}
             } = Journal.metadata(entry)

      assert id == claims["id"]

      assert Repo.get_by(AssertionUse, gateway: "macus", assertion_id: id).journal_sequence ==
               sequence
    end

    test "the journal does not confirm a guess at an omitted query", %{
      private: private,
      seed: seed
    } do
      # What someone who knows every other claim would try. One is admitted, one refused.
      requests =
        for scopes <- [["incus.native"], []] do
          claims =
            claims(%{
              "host" => "incus.macus.internal",
              "path" => "/1.0/operations/6d1c/websocket?secret=omitted-query-marker",
              "scopes" => scopes
            })

          {claims, Assertion.sign(claims, private)}
        end

      for {claims, header} <- requests, do: admit(request(claims, header), seed)
      assert [_] = entries("routed_request")
      assert [_] = entries("refusal")

      stored = stored()

      for {claims, header} <- requests do
        ["v1", payload, signature] = String.split(header, ".")
        guess = CanonicalJSON.encode!(claims)
        assert Base.url_encode64(guess, padding: false) == payload

        # The entry still binds the complete request.
        assert stored =~ sha256(header)

        # Without the signature, which is not stored, a right guess matches nothing.
        for derived <- [guess, payload, "v1." <> payload, "exos-assertion/1" <> <<0>> <> guess],
            do: refute(stored =~ sha256(derived))

        for hidden <- ["omitted-query-marker", signature, sha256(signature)],
            do: refute(stored =~ hidden)
      end
    end

    test "only the admitted assertion can be delivered, not the same claims signed again", %{
      private: private,
      seed: seed
    } do
      claims = claims()
      {:ok, admitted} = admit(signed_request(claims, private), seed)
      {:ok, %{assertion: again}} = Assertion.decode(Assertion.sign(claims, private))

      assert %{again | sha256: admitted.assertion.sha256} == admitted.assertion
      sequence = admitted.journal_sequence
      assert Journal.take_delivery(again, sequence) == {:error, :assertion_replayed}
      assert Journal.take_delivery(admitted.assertion, sequence) == :ok
    end

    test "an ExOS context on the apex needs no host scope", %{private: private, seed: seed} do
      claims =
        claims(%{
          "host" => "macus.internal",
          "path" => "/catalog/search",
          "method" => "POST",
          "scopes" => []
        })

      assert {:ok, %Admitted{route: {:context, "catalog"}}} =
               admit(signed_request(claims, private), seed)
    end

    test "a native Incus request carries the client fingerprint", %{private: private, seed: seed} do
      fingerprint = String.duplicate("0f", 32)

      claims =
        claims(%{
          "host" => "incus.macus.internal",
          "path" => "/1.0/instances?recursion=1",
          "tls_client_sha256" => fingerprint
        })

      assert {:ok, %Admitted{assertion: %Assertion{tls_client_sha256: ^fingerprint}} = admitted} =
               admit(signed_request(claims, private), seed)

      assert Journal.metadata(Repo.get!(Entry, admitted.journal_sequence))["tls_client_sha256"] ==
               fingerprint
    end

    test "header case and uncovered headers do not affect the binding", %{
      private: private,
      seed: seed
    } do
      claims =
        claims(%{
          "method" => "POST",
          "headers_sha256" => Headers.sha256([{"content-type", "application/json"}])
        })

      headers = [
        {"Content-Type", "application/json"},
        {"user-agent", "docker"},
        {"x-forwarded-for", "10.0.0.2"}
      ]

      assert {:ok, _} = admit(signed_request(claims, private, headers), seed)
    end

    test "freshness tolerates 30 seconds of skew either way", %{private: private, seed: seed} do
      now = now()

      late = claims(%{"issued_at" => now - 70_000, "deadline" => now - 10_000})
      early = claims(%{"issued_at" => now + 10_000, "deadline" => now + 60_000})

      assert {:ok, _} = admit(signed_request(late, private), seed, now: now)
      assert {:ok, _} = admit(signed_request(early, private), seed, now: now)
    end
  end

  describe "a provider request that changes something" do
    @create "/v1.51/containers/create?name=hidden-query-marker"

    defp create(changes \\ %{}),
      do: claims(Map.merge(%{"method" => "POST", "path" => @create}, changes))

    defp other_reader(seed) do
      {public, private} = SealReader.keypair()
      reader = %{seed.reader | public_key: public, key_id: sha256(public)}
      {%{seed | reader: reader}, private}
    end

    test "has its query only in sealed content", %{private: private, seed: seed} do
      {:ok, admitted} = admit(signed_request(create(), private), seed)
      entry = Repo.get!(Entry, admitted.journal_sequence)

      assert %{"path" => "/v1.51/containers/create", "query_omitted" => true} =
               Journal.metadata(entry)

      assert open_content(entry) == @create
      refute stored() =~ "hidden-query-marker"
      assert Repo.one!(AssertionUse).journal_sequence == entry.sequence
      assert {:ok, _} = Journal.verify_chain()
    end

    test "is told apart by its method alone", %{private: private, seed: seed} do
      sealed = fn method, path ->
        {:ok, admitted} =
          admit(signed_request(create(%{"method" => method, "path" => path}), private), seed)

        Repo.exists?(from c in Content, where: c.journal_sequence == ^admitted.journal_sequence)
      end

      for method <- ~w(POST PUT PATCH DELETE PURGE), do: assert(sealed.(method, @create))
      for method <- ~w(GET HEAD OPTIONS), do: refute(sealed.(method, @create))
      refute sealed.("POST", "/containers/web/start")
    end

    test "is refused without a reader key and keeps its assertion", %{
      private: private,
      seed: seed
    } do
      without = %{seed | reader: nil}
      requests = for path <- [@create, "/containers/web/start"], do: create(%{"path" => path})
      requests = Enum.map(requests, &signed_request(&1, private))

      for provisioned <- [without, {:error, :no_seed}], request <- requests do
        :ok = Keys.put(provisioned)
        error = refused(admit(request, without))
        assert error.code == :reader_key_unavailable
        assert Error.status(error) == 503
        assert Error.retryable?(error)
      end

      assert Repo.aggregate(AssertionUse, :count) == 0
      assert entries("routed_request") == []
      assert [one, _] = entries("refusal")

      assert %{"code" => "reader_key_unavailable", "query_omitted" => true} =
               Journal.metadata(one)

      refute stored() =~ "hidden-query-marker"

      # What changes nothing is served, and so is an ExOS context.
      assert {:ok, _} = admit(signed_request(claims(), private), without)
      context = %{"host" => "macus.internal", "path" => "/executions"}
      assert {:ok, _} = admit(signed_request(create(context), private), without)

      :ok = Keys.put(seed)
      for request <- requests, do: assert({:ok, _} = admit(request, seed))

      # The reader key is checked before the replay.
      :ok = Keys.put(without)

      for request <- requests,
          do: assert(refused(admit(request, without)).code == :reader_key_unavailable)
    end

    test "is sealed to the new key if it is replaced during admission", %{
      private: private,
      seed: seed
    } do
      {rotated, new} = other_reader(seed)
      request = signed_request(create(), private)
      task = queue_dispatch(fn -> admit(request, seed) end, fn -> Keys.put(rotated) end)
      assert {:ok, admitted} = Task.await(task)

      assert [content] = Repo.all(Content)
      assert content.journal_sequence == admitted.journal_sequence
      context = Content.context(host_id(), content.id)
      assert SealReader.open(new, context, content.sealed) == @create
      assert [policy] = entries("policy")
      assert Journal.metadata(policy)["key_id"] == rotated.reader.key_id
      assert policy.sequence < admitted.journal_sequence
    end

    test "is refused if the key is withdrawn during admission", %{private: private, seed: seed} do
      for path <- [@create, "/containers/web/start"] do
        :ok = Keys.put(seed)
        request = signed_request(create(%{"path" => path}), private)
        withdraw = fn -> Keys.put(%{seed | reader: nil}) end
        task = queue_dispatch(fn -> admit(request, seed) end, withdraw)
        assert refused(Task.await(task)).code == :reader_key_unavailable
      end

      assert entries("routed_request") == []
      assert Repo.aggregate(AssertionUse, :count) == 0
    end
  end

  test "the digest of a provider's body is journaled only above 64 KiB", %{
    private: private,
    seed: seed
  } do
    recorded = fn claims ->
      {:ok, admitted} = admit(signed_request(claims, private), seed)
      Journal.metadata(Repo.get!(Entry, admitted.journal_sequence))["body"]
    end

    for method <- ["GET", "POST"], length <- [0, 1, 65_536, 65_537] do
      digest = sha256(String.duplicate("x", length))
      body = %{"length" => length, "sha256" => digest}
      claims = claims(%{"method" => method, "body" => body})
      expected = if length > 65_536, do: body, else: %{"length" => length}
      assert recorded.(claims) == expected

      # The receipt of an execution is bound to the digest of its body.
      context = %{"host" => "macus.internal", "path" => "/executions"}
      assert recorded.(claims(Map.merge(context, %{"method" => method, "body" => body}))) == body
    end
  end

  describe "refusals before authentication are not journaled" do
    test "a legacy Ed25519 signature is refused without a replay claim", %{seed: seed} do
      {_, private} = :crypto.generate_key(:eddsa, :ed25519)
      claims = claims()
      payload = ExOS.CanonicalJSON.encode!(claims)

      signature =
        :crypto.sign(:eddsa, :none, "exos-assertion/1" <> <<0>> <> payload, [private, :ed25519])

      value =
        "v1." <>
          Base.url_encode64(payload, padding: false) <>
          "." <> Base.url_encode64(signature, padding: false)

      error = refused(admit(request(claims, value), seed))
      assert error.code == :signature_invalid
      assert Error.status(error) == 401
      assert Repo.aggregate(Entry, :count) == 0
      assert Repo.aggregate(AssertionUse, :count) == 0
    end

    test "no seed is keys_unavailable", %{private: private} do
      :ok = Keys.put({:error, :no_seed})
      error = refused(Admission.admit(signed_request(claims(), private)))
      assert error.code == :keys_unavailable
      assert Error.status(error) == 503
    end

    test "missing forwarded headers", %{private: private, seed: seed} do
      request = %{signed_request(claims(), private) | uri: nil}
      assert refused(admit(request, seed)).code == :forwarded_request_invalid
    end

    test "missing, malformed, forged and unknown-key assertions", %{private: private, seed: seed} do
      {_, other} = keypair()
      claims = claims()

      for {request, code} <- [
            {request(claims, nil), :assertion_missing},
            {request(claims, "v1.garbage"), :assertion_malformed},
            {signed_request(claims, other), :signature_invalid},
            {signed_request(claims(%{"key_id" => "unknown"}), private), :unknown_key}
          ] do
        error = refused(admit(request, seed))
        assert error.code == code
        assert Error.status(error) == 401
      end

      assert Repo.aggregate(Entry, :count) == 0
    end
  end

  describe "refusals after authentication are journaled without bodies" do
    test "an assertion for another host", %{private: private, seed: seed} do
      assert refused(admit(signed_request(claims(%{"audience" => "exos-pi-1"}), private), seed)).code ==
               :wrong_audience
    end

    test "expired, future-dated and over-long assertions", %{private: private, seed: seed} do
      now = now()

      for {claims, code} <- [
            {claims(%{"issued_at" => now - 91_000, "deadline" => now - 31_000}),
             :assertion_expired},
            {claims(%{"issued_at" => now + 120_000, "deadline" => now + 150_000}),
             :assertion_not_yet_valid},
            {claims(%{"issued_at" => now, "deadline" => now + 600_000}),
             :assertion_lifetime_invalid},
            {claims(%{"issued_at" => now, "deadline" => now}), :assertion_lifetime_invalid}
          ] do
        error = refused(admit(signed_request(claims, private), seed, now: now))
        assert error.code == code
        assert Error.status(error) == 401
      end

      assert length(entries("refusal")) == 4
    end

    test "replaying one expired assertion journals one refusal", %{
      private: private,
      seed: seed
    } do
      now = now()
      claims = claims(%{"issued_at" => now - 91_000, "deadline" => now - 31_000})
      request = signed_request(claims, private)

      for offset <- 0..9 do
        assert refused(admit(request, seed, now: now + offset * 60_000)).code ==
                 :assertion_expired
      end

      assert [refusal] = entries("refusal")
      assert Journal.metadata(refusal)["assertion_id"] == claims["id"]
      assert Journal.verify_chain() == {:ok, 1}
    end

    test "another assertion, or another code, is journaled again", %{
      private: private,
      seed: seed
    } do
      now = now()
      expired = %{"issued_at" => now - 91_000, "deadline" => now - 31_000}
      first = claims(expired)
      request = signed_request(first, private)

      # The same signed assertion, refused for two different reasons.
      assert refused(admit(%{request | method: "DELETE"}, seed, now: now - 40_000)).code ==
               :request_mismatch

      assert refused(admit(request, seed, now: now)).code == :assertion_expired
      assert refused(admit(request, seed, now: now + 1)).code == :assertion_expired

      assert refused(admit(signed_request(claims(expired), private), seed, now: now)).code ==
               :assertion_expired

      assert entries("refusal") |> Enum.map(&Journal.metadata(&1)["code"]) == [
               "request_mismatch",
               "assertion_expired",
               "assertion_expired"
             ]
    end

    test "an assertion bound to another request", %{private: private, seed: seed} do
      claims = claims(%{"host" => "incus.macus.internal", "path" => "/1.0/instances"})
      header = Assertion.sign(claims, private)

      cases = [
        {%{request(claims, header) | method: "DELETE", uri: "/1.0/instances/web"}, "method"},
        {%{request(claims, header) | host: "docker.macus.internal"}, "host"},
        {%{request(claims, header) | uri: "/1.0/instances?all=1"}, "path"},
        {%{request(claims, header) | headers: [{"if-match", "\"xyz\""}]}, "headers"}
      ]

      for {request, field} <- cases do
        error = refused(admit(request, seed))
        assert {error.code, error.field} == {:request_mismatch, field}
        assert Error.status(error) == 403
      end

      # One assertion, one code: only the first mismatch is journaled.
      assert [refusal] = entries("refusal")
      metadata = Journal.metadata(refusal)
      assert {metadata["code"], metadata["field"]} == {"request_mismatch", "method"}
      refute Map.has_key?(metadata, "body")
      assert Repo.aggregate(AssertionUse, :count) == 0
    end

    test "a changed precondition header", %{private: private, seed: seed} do
      claims =
        claims(%{
          "method" => "PUT",
          "headers_sha256" => Headers.sha256([{"if-match", "\"abc\""}])
        })

      request = signed_request(claims, private, [{"If-Match", "\"xyz\""}])
      assert %Error{code: :request_mismatch, field: "headers"} = refused(admit(request, seed))
    end

    test "a target this host does not serve", %{private: private, seed: seed} do
      assert refused(admit(signed_request(claims(%{"target" => "tgt_other"}), private), seed)).code ==
               :wrong_target
    end

    test "an agent reaching for native Incus lacks incus.native", %{private: private, seed: seed} do
      claims =
        claims(%{
          "principal" => "agent:claude",
          "scopes" => ["catalog.read"],
          "host" => "incus.macus.internal"
        })

      error = refused(admit(signed_request(claims, private), seed))
      assert {error.code, error.scope} == {:scope_missing, "incus.native"}
      assert Error.status(error) == 403
      assert [refusal] = entries("refusal")
      assert refusal.principal == "agent:claude"
      assert Journal.metadata(refusal)["scope"] == "incus.native"
      # Nobody read which project it is about.
      assert {refusal.namespace, Journal.metadata(refusal)["namespace_unknown"]} == {nil, true}
    end

    test "Docker without docker.engine", %{private: private, seed: seed} do
      claims = claims(%{"scopes" => ["incus.native"]})

      assert %Error{code: :scope_missing, scope: "docker.engine"} =
               refused(admit(signed_request(claims, private), seed))
    end

    test "workload paths on the ExOS host and the admission route itself", %{
      private: private,
      seed: seed
    } do
      for path <- ["/1.0/instances", "/containers/json", "/admission"] do
        claims = claims(%{"host" => "macus.internal", "path" => path})
        error = refused(admit(signed_request(claims, private), seed))
        assert error.code == :unknown_route
        assert Error.status(error) == 404
      end
    end

    test "an unknown host label", %{private: private, seed: seed} do
      claims = claims(%{"host" => "preview.macus.internal"})
      assert refused(admit(signed_request(claims, private), seed)).code == :host_not_routed
    end
  end

  describe "replay window" do
    test "a second use is refused and journaled", %{private: private, seed: seed} do
      request = signed_request(claims(), private)
      assert {:ok, _} = admit(request, seed)
      error = refused(admit(request, seed))
      assert error.code == :assertion_replayed
      assert Error.status(error) == 401
      assert length(entries("routed_request")) == 1
      assert [refusal] = entries("refusal")
      assert Journal.metadata(refusal)["code"] == "assertion_replayed"
    end

    test "replaying an admitted assertion journals one assertion_replayed refusal", %{
      private: private,
      seed: seed
    } do
      request = signed_request(claims(), private)
      assert {:ok, _} = admit(request, seed)

      for _ <- 1..5, do: assert(refused(admit(request, seed)).code == :assertion_replayed)

      assert length(entries("routed_request")) == 1
      assert [refusal] = entries("refusal")
      assert Journal.metadata(refusal)["code"] == "assertion_replayed"
      assert Journal.verify_chain() == {:ok, 2}
    end

    test "a replay after the writer restarts is refused", %{private: private, seed: seed} do
      request = signed_request(claims(), private)
      assert {:ok, _} = admit(request, seed)

      :ok = Supervisor.terminate_child(ExOS.Supervisor, Journal.Writer)
      {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Journal.Writer)

      assert refused(admit(request, seed)).code == :assertion_replayed
    end

    test "the window lives in the database, not in process memory", %{
      private: private,
      seed: seed
    } do
      claims = claims()

      # A claim recorded by an earlier run of ExOS.
      Repo.insert!(%AssertionUse{
        gateway: "macus",
        assertion_id: claims["id"],
        expires_at: claims["deadline"] + 30_000,
        journal_sequence: 1
      })

      assert refused(admit(signed_request(claims, private), seed)).code == :assertion_replayed
    end

    test "concurrent duplicates admit exactly once", %{private: private, seed: seed} do
      request = signed_request(claims(), private)

      results =
        1..8
        |> Enum.map(fn _ -> Task.async(fn -> admit(request, seed) end) end)
        |> Enum.map(&Task.await/1)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &match?({:error, %Error{code: :assertion_replayed}}, &1)) == 7
    end

    test "a rollback inside the clock tolerance cannot reopen a pruned ID", %{
      private: private,
      seed: seed
    } do
      now = now()
      first = claims(%{"issued_at" => now - 60_000, "deadline" => now - 30_000})
      request = signed_request(first, private)

      assert {:ok, _} = admit(request, seed, now: now)
      assert {:ok, _} = admit(signed_request(claims(), private), seed, now: now + 30_000)
      assert refused(admit(request, seed, now: now)).code == :assertion_replayed
    end

    test "expired claims are pruned while still refused by expiry", %{
      private: private,
      seed: seed
    } do
      now = now()
      old = claims(%{"issued_at" => now - 120_000, "deadline" => now - 60_000})

      Repo.insert!(%AssertionUse{
        gateway: "macus",
        assertion_id: old["id"],
        expires_at: now - 30_001,
        journal_sequence: 1
      })

      assert {:ok, _} = admit(signed_request(claims(), private), seed, now: now)
      refute Repo.get_by(AssertionUse, assertion_id: old["id"])

      assert refused(admit(signed_request(old, private), seed, now: now)).code ==
               :assertion_expired
    end
  end

  describe "failing closed" do
    test "a journal that cannot append refuses without consuming the assertion", %{
      private: private,
      seed: seed
    } do
      request = signed_request(claims(), private)

      Repo.query!("""
      CREATE TRIGGER journal_full BEFORE INSERT ON journal_entries
      BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END
      """)

      error = refused(admit(request, seed))
      assert error.code == :journal_unavailable
      assert Error.status(error) == 503
      assert Error.retryable?(error)
      assert Repo.aggregate(AssertionUse, :count) == 0

      Repo.query!("DROP TRIGGER journal_full")
      assert {:ok, %Admitted{}} = admit(request, seed)
    end

    test "a stopped journal writer refuses", %{private: private, seed: seed} do
      :ok = Supervisor.terminate_child(ExOS.Supervisor, Journal.Writer)
      on_exit(fn -> Supervisor.restart_child(ExOS.Supervisor, Journal.Writer) end)
      assert refused(admit(signed_request(claims(), private), seed)).code == :journal_unavailable
    end

    test "a clock behind the journal admits nothing", %{private: private, seed: seed} do
      now = now()
      {:ok, _} = Journal.append(%{kind: "refusal"}, now: now + 3_600_000)

      error = refused(admit(signed_request(claims(), private), seed, now: now))
      assert error.code == :clock_unreliable
      assert Error.status(error) == 503
      assert entries("refusal") |> length() == 1
      assert Repo.aggregate(AssertionUse, :count) == 0
    end
  end

  test "every code has a status and only 503 codes are retryable" do
    for code <- Error.codes() do
      error = Error.new(code)
      assert Error.status(error) in [400, 401, 403, 404, 410, 503]
      assert Error.retryable?(error) == (Error.status(error) == 503)
      assert %{"error" => %{"code" => _, "message" => _, "retryable" => _}} = Error.to_map(error)
    end
  end
end
