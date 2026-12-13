defmodule ExOS.Web.AdmissionControllerTest do
  use ExOS.ConnCase

  alias ExOS.Assertion
  alias ExOS.Gateway.Keys

  setup do
    {public, private} = keypair()
    :ok = Keys.put(seed(public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    {:ok, private: private}
  end

  defp forward_auth(conn, claims, header, extra \\ []) do
    conn
    |> put_req_header("x-forwarded-method", claims["method"])
    |> put_req_header("x-forwarded-host", claims["host"])
    |> put_req_header("x-forwarded-uri", claims["path"])
    |> then(fn conn ->
      if header, do: put_req_header(conn, "exos-assertion", header), else: conn
    end)
    |> then(fn conn ->
      Enum.reduce(extra, conn, fn {k, v}, conn -> put_req_header(conn, k, v) end)
    end)
    |> get("/admission")
  end

  test "an admitted request answers 204 with the verified identity", %{
    conn: conn,
    private: private
  } do
    fingerprint = String.duplicate("ab", 32)

    claims =
      claims(%{
        "host" => "incus.macus.internal",
        "path" => "/1.0",
        "tls_client_sha256" => fingerprint
      })

    conn = forward_auth(conn, claims, Assertion.sign(claims, private))

    assert conn.status == 204
    assert get_resp_header(conn, "exos-principal") == ["owner"]
    assert get_resp_header(conn, "exos-gateway") == ["macus"]
    assert get_resp_header(conn, "exos-scopes") == ["docker.engine incus.native"]
    assert get_resp_header(conn, "exos-target") == [host_id()]
    assert get_resp_header(conn, "exos-assertion-id") == [claims["id"]]
    assert [sequence] = get_resp_header(conn, "exos-journal-sequence")
    assert String.to_integer(sequence) >= 1
    assert get_resp_header(conn, "exos-client-sha256") == [fingerprint]
  end

  test "a refusal is typed JSON with www-authenticate on 401", %{conn: conn, private: private} do
    now = now()
    claims = claims(%{"issued_at" => now - 120_000, "deadline" => now - 60_000})
    conn = forward_auth(conn, claims, Assertion.sign(claims, private))

    assert conn.status == 401
    assert get_resp_header(conn, "www-authenticate") == ["exos-assertion"]
    assert get_resp_header(conn, "exos-principal") == []

    assert %{
             "error" =>
               %{"code" => "assertion_expired", "message" => _, "retryable" => false} = error
           } =
             json_response(conn, 401)

    refute Map.has_key?(error, "field")
  end

  test "the upstream Accept header does not negotiate the admission response", %{
    conn: conn,
    private: private
  } do
    claims = claims()
    headers = [{"accept", "application/octet-stream"}]
    admitted = forward_auth(conn, claims, Assertion.sign(claims, private), headers)
    assert admitted.status == 204
    assert get_resp_header(admitted, "exos-principal") == ["owner"]

    refused = forward_auth(conn, claims, nil, headers)
    assert %{"error" => %{"code" => "assertion_missing"}} = json_response(refused, 401)
    assert get_resp_header(refused, "www-authenticate") == ["exos-assertion"]
  end

  test "a missing assertion is 401 assertion_missing", %{conn: conn} do
    conn = forward_auth(conn, claims(), nil)
    assert %{"error" => %{"code" => "assertion_missing"}} = json_response(conn, 401)
  end

  test "a request mismatch names the field", %{conn: conn, private: private} do
    claims = claims()

    conn =
      forward_auth(
        conn,
        %{claims | "path" => "/containers/json?all=1"},
        Assertion.sign(claims, private)
      )

    assert %{"error" => %{"code" => "request_mismatch", "field" => "path"}} =
             json_response(conn, 403)
  end

  test "a missing scope names the scope", %{conn: conn, private: private} do
    claims = claims(%{"scopes" => ["workloads.read"]})
    conn = forward_auth(conn, claims, Assertion.sign(claims, private))

    assert %{"error" => %{"code" => "scope_missing", "scope" => "docker.engine"}} =
             json_response(conn, 403)
  end

  test "repeated forwarded headers are refused as ambiguous", %{conn: conn, private: private} do
    claims = claims()

    conn =
      conn
      |> put_req_header("x-forwarded-method", claims["method"])
      |> put_req_header("x-forwarded-host", claims["host"])
      |> put_req_header("x-forwarded-uri", claims["path"])
      |> put_req_header("exos-assertion", Assertion.sign(claims, private))
      |> Map.update!(:req_headers, &[{"x-forwarded-uri", "/other"} | &1])
      |> get("/admission")

    assert %{"error" => %{"code" => "forwarded_request_invalid"}} = json_response(conn, 400)
  end

  test "no seed is 503 keys_unavailable", %{conn: conn, private: private} do
    :ok = Keys.put({:error, :no_seed})
    claims = claims()
    conn = forward_auth(conn, claims, Assertion.sign(claims, private))

    assert %{"error" => %{"code" => "keys_unavailable", "retryable" => true}} =
             json_response(conn, 503)
  end

  test "provider, MCP and version-prefixed paths are unknown routes", %{conn: conn} do
    for path <- ["/1.0/instances", "/mcp", "/v1/catalog"] do
      assert %{"error" => %{"code" => "unknown_route"}} = conn |> get(path) |> json_response(404)
    end
  end
end
