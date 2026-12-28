defmodule ExOS.Web.WorkloadRouterTest do
  @moduledoc """
  What the router gets from core for each refusal in the `workload-router` spec, over
  `GET /admission`. `nix/tests/router.nix` tests the router itself.
  """
  use ExOS.ConnCase

  import Ecto.Query
  import ExUnit.CaptureLog

  alias ExOS.{Assertion, Journal, Repo}
  alias ExOS.Capability.Audit
  alias ExOS.Executions.Events
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{AssertionUse, Content, Entry}

  @secret "s3cr3t-value"

  setup do
    {public, private} = keypair()
    :ok = Keys.put(seed(public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    {:ok, private: private}
  end

  defp admission(claims, assertion, changes \\ %{}) do
    sent = Map.merge(claims, changes)

    build_conn()
    |> put_req_header("x-forwarded-method", sent["method"])
    |> put_req_header("x-forwarded-host", sent["host"])
    |> put_req_header("x-forwarded-uri", sent["path"])
    |> then(&if(assertion, do: put_req_header(&1, "exos-assertion", assertion), else: &1))
    |> get("/admission")
  end

  defp signed(claims, private), do: admission(claims, Assertion.sign(claims, private))

  # A refusal gives the router nothing to copy onto a forwarded request.
  defp refused(conn, status, code) do
    assert %{"error" => %{"code" => ^code} = error} = json_response(conn, status)
    assert for({"exos-" <> _ = name, _} <- conn.resp_headers, do: name) == []
    assert error["retryable"] == (status == 503)
    error
  end

  defp entries, do: Repo.all(from(e in Entry, order_by: e.sequence))
  defp kinds, do: Enum.map(entries(), & &1.kind)

  test "a missing or forged assertion is refused and not journaled", %{private: private} do
    {_, other} = keypair()
    refused(admission(claims(), nil), 401, "assertion_missing")
    refused(signed(claims(), other), 401, "signature_invalid")
    refused(signed(claims(%{"key_id" => "other"}), private), 401, "unknown_key")
    assert entries() == []
  end

  test "a replayed assertion is refused", %{private: private} do
    claims = claims()
    assertion = Assertion.sign(claims, private)
    assert admission(claims, assertion).status == 204
    refused(admission(claims, assertion), 401, "assertion_replayed")
    assert kinds() == ["routed_request", "refusal"]
  end

  test "an assertion for another request is refused without its contents", %{private: private} do
    claims = claims(%{"host" => "incus.macus.internal", "path" => "/1.0/instances"})
    assertion = Assertion.sign(claims, private)
    changes = %{"method" => "DELETE", "path" => "/1.0/instances/web?#{@secret}"}

    assert refused(admission(claims, assertion, changes), 403, "request_mismatch")["field"] ==
             "method"

    assert [%Entry{kind: "refusal"} = refusal] = entries()
    refute refusal.metadata =~ @secret
    refute Map.has_key?(Journal.metadata(refusal), "body")
  end

  test "each provider host needs its own scope", %{private: private} do
    for {label, scope, other} <- [
          {"incus", "incus.native", "docker.engine"},
          {"docker", "docker.engine", "incus.native"}
        ],
        scopes <- [["catalog.read"], [other]] do
      claims =
        claims(%{
          "principal" => "agent:claude",
          "scopes" => scopes,
          "host" => label <> ".macus.internal"
        })

      assert refused(signed(claims, private), 403, "scope_missing")["scope"] == scope
    end

    assert Enum.uniq(kinds()) == ["refusal"]
  end

  test "a host that no provider serves is refused", %{private: private} do
    for host <- ["preview.macus.internal", "x.docker.macus.internal", "localhost"] do
      refused(signed(claims(%{"host" => host}), private), 403, "host_not_routed")
    end
  end

  test "the provider protocol is no route on any host, however it is spelled", %{
    private: private
  } do
    hosts = ["docker.macus.internal", "incus.macus.internal:8443", "macus.internal"]

    paths =
      ~w(/provider /provider/submissions /provider?a=1 //provider/plans /%70rovider/plans) ++
        ~w(/./provider/plans /1.0/../provider/plans /1.0/%2e%2e/provider /provider//../x /provider/../info)

    for host <- hosts, path <- paths do
      refused(signed(claims(%{"host" => host, "path" => path}), private), 404, "unknown_route")
    end

    assert Enum.uniq(kinds()) == ["refusal"]

    # Only the first segment names the protocol.
    for path <- ["/containers/provider/json", "/providers", "/"] do
      assert signed(claims(%{"path" => path}), private).status == 204
    end
  end

  test "a journal that cannot append refuses the request", %{private: private} do
    claims = claims()
    assertion = Assertion.sign(claims, private)

    Repo.query!("""
    CREATE TRIGGER journal_full BEFORE INSERT ON journal_entries
    BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END
    """)

    refused(admission(claims, assertion), 503, "journal_unavailable")
    assert entries() == []
    assert Repo.aggregate(AssertionUse, :count) == 0

    Repo.query!("DROP TRIGGER journal_full")
    assert admission(claims, assertion).status == 204
  end

  test "a streamed body is refused on every host", %{private: private} do
    for changes <- [
          %{"path" => "/images/load"},
          %{"host" => "incus.macus.internal", "path" => "/1.0/images"},
          %{"host" => "macus.internal", "path" => "/executions"}
        ] do
      claims = claims(Map.merge(changes, %{"method" => "POST", "body" => %{"streamed" => true}}))
      refused(signed(claims, private), 403, "body_integrity")
    end

    assert kinds() == ["refusal", "refusal", "refusal"]
    assert Repo.aggregate(AssertionUse, :count) == 0
  end

  describe "with streamed bodies" do
    setup do
      config = Application.fetch_env!(:exos, ExOS.Admission)
      on_exit(fn -> Application.put_env(:exos, ExOS.Admission, config) end)
      Application.put_env(:exos, ExOS.Admission, Keyword.put(config, :streamed_bodies, true))
    end

    @load %{"method" => "POST", "path" => "/images/load", "body" => %{"streamed" => true}}

    test "the router gets the key that signed the assertion, and only for them" do
      {old, _} = keypair()
      {public, private} = keypair()
      seed = seed(old)
      key = seed.keys[{"macus", "k1"}]
      keys = Map.put(seed.keys, {"macus", "k2"}, %{key | key_id: "k2", public_key: public})
      :ok = Keys.put(%{seed | keys: keys})

      streamed = signed(claims(Map.put(@load, "key_id", "k2")), private)
      assert streamed.status == 204
      assert [encoded] = get_resp_header(streamed, "exos-gateway-key")
      assert Base.url_decode64!(encoded, padding: false) == public
      assert Jason.decode!(List.last(entries()).metadata)["body"] == %{"streamed" => true}

      inline = signed(claims(%{"key_id" => "k2"}), private)
      assert inline.status == 204
      assert get_resp_header(inline, "exos-gateway-key") == []
    end

    test "a refused request does not bring a key", %{private: private} do
      {_, other} = keypair()
      claims = claims(@load)
      refused(signed(claims, other), 401, "signature_invalid")
      refused(signed(Map.put(claims, "scopes", []), private), 403, "scope_missing")
      assert signed(claims, private).status == 204
      refused(signed(claims, private), 401, "assertion_replayed")

      :ok = Keys.put(%{seed(<<0::15_616>>) | keys: %{}})
      refused(signed(claims(@load), private), 401, "unknown_key")
    end

    test "ExOS itself still takes none", %{private: private} do
      context = %{"host" => "macus.internal", "path" => "/executions"}
      refused(signed(claims(Map.merge(@load, context)), private), 403, "body_integrity")
      assert kinds() == ["refusal"]
    end
  end

  test "the query of a provider request is neither journaled nor logged", %{private: private} do
    incus = %{"host" => "incus.macus.internal"}
    websocket = "/1.0/operations/6d1c/websocket"
    path = "#{websocket}?secret=#{@secret}"
    build = %{"method" => "POST", "path" => "/build?buildargs=#{@secret}"}

    # The journal writer logs from its own process, so raise the level for all of them.
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        assert signed(claims(Map.put(incus, "path", path)), private).status == 204
        assert signed(claims(build), private).status == 204

        # Refusals for the scope, the route and the host.
        for changes <- [
              Map.merge(incus, %{"path" => path, "scopes" => []}),
              %{"host" => "macus.internal", "path" => path},
              %{"host" => "preview.macus.internal", "path" => path}
            ] do
          assert signed(claims(changes), private).status in [403, 404]
        end
      end)

    assert log =~ "GET /admission"
    refute log =~ @secret

    assert ["routed_request", "policy", "routed_request" | _] = kinds()
    assert [first, _, second | refusals] = Enum.map(entries(), &Journal.metadata/1)
    assert %{"path" => ^websocket, "query_omitted" => true, "route" => "incus"} = first
    assert %{"path" => "/build", "query_omitted" => true, "route" => "docker"} = second
    assert length(refusals) == 3

    for refusal <- refusals,
        do: assert(%{"path" => ^websocket, "query_omitted" => true} = refusal)

    for table <- ~w(journal_entries journal_contents assertion_uses) do
      rows = Repo.query!("SELECT * FROM #{table}").rows
      refute inspect(rows, limit: :infinity, printable_limit: :infinity) =~ @secret
    end

    # The request that changes something has it for whoever holds the reader key.
    assert [_, _, %{sequence: sequence} = build | _] = entries()
    assert open_content(build) == "/build?buildargs=#{@secret}"
    assert [%Content{journal_sequence: ^sequence}] = Repo.all(Content)

    # An operator's feed passes these entries and shows nothing of them.
    operator = %{
      gateway: "macus",
      principal: "owner",
      target: host_id(),
      scopes: ["journal.read"],
      api_version: "1",
      generation: nil
    }

    :error = Application.fetch_env(:exos, Audit)
    on_exit(fn -> Application.delete_env(:exos, Audit) end)
    Application.put_env(:exos, Audit, %{{"macus", "owner", host_id()} => ["journal.read"]})
    assert {:ok, page} = Events.page(operator, "activity:" <> host_id(), 0)
    assert %{events: [], after: 6, more: false} = page
  end

  test "a context request keeps its query, and a path without one says nothing", %{
    private: private
  } do
    context = %{"host" => "macus.internal", "path" => "/journal?after=17"}
    assert signed(claims(context), private).status == 204
    assert signed(claims(), private).status == 204

    assert [%{"path" => "/journal?after=17"} = first, %{"path" => "/containers/json"} = second] =
             Enum.map(entries(), &Journal.metadata/1)

    refute Map.has_key?(first, "query_omitted")
    refute Map.has_key?(second, "query_omitted")
  end

  # The router's readiness route asks this, because core accepts nothing unsigned.
  test "an empty probe tells whether core can admit, and leaves no trace" do
    refused(get(build_conn(), "/admission"), 400, "forwarded_request_invalid")
    :ok = Keys.put({:error, :no_seed})
    refused(get(build_conn(), "/admission"), 503, "keys_unavailable")
    assert entries() == []
  end
end
