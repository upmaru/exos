defmodule ExOS.Web.CatalogControllerTest do
  use ExOS.ConnCase

  alias ExOS.{Assertion, Capability, Dispatcher, Repo}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.Registry
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys

  defmodule Fixture do
    @behaviour ExOS.Capability
    @impl true
    def descriptor, do: Process.get(:catalog_descriptor)
    @impl true
    def execute(_, _), do: raise("discovery never executes a capability")
  end

  @scopes ["package.manage"]
  @text %{"type" => "string", "maxLength" => 64}
  @input %{
    "type" => "object",
    "properties" => %{"name" => @text, "profile" => @text},
    "required" => ["name", "profile"],
    "additionalProperties" => false
  }
  @result %{
    "type" => "object",
    "properties" => %{"generation" => %{"type" => "integer"}},
    "required" => ["generation"],
    "additionalProperties" => false
  }
  @install %{
    operation_id: "package.install",
    contract_version: "2",
    description: "Install a package in a managed profile.",
    usage:
      "Set name to git and profile to your approved profile. Review the plan before approval.",
    permissions: @scopes,
    resource_fields: ["profile"],
    namespace_field: nil,
    input_schema: @input,
    result_schema: @result,
    effects: :destructive,
    approval: :required,
    idempotent: false,
    failure_codes: [:failed],
    rollback: :unsupported
  }

  setup do
    {public, key} = keypair()
    :ok = Keys.put(seed(public))
    previous = Application.fetch_env(:exos, Dispatcher)

    on_exit(fn ->
      Keys.put({:error, :no_seed})

      case previous do
        {:ok, config} -> Application.put_env(:exos, Dispatcher, config)
        :error -> Application.delete_env(:exos, Dispatcher)
      end
    end)

    register(@install)
    grant([@install.operation_id])
    {:ok, key: key}
  end

  test "bootstrap advertises only visible IDs and versions, then search returns the full contract",
       %{key: key} do
    register(%{@install | operation_id: "package.hidden", usage: "Private usage."})
    conn = catalog(key)
    assert get_resp_header(conn, "cache-control") == ["no-store"]

    assert json_response(conn, 200) == %{
             "execution_api_versions" => ["1"],
             "operations" => [%{"operation_id" => "package.install", "contract_version" => "2"}]
           }

    for query <- ["package.install", "install git", "git"] do
      response = search(key, %{"query" => query})
      assert %{"results" => [hit], "truncated" => false} = json_response(response, 200)
      assert hit == Jason.decode!(Jason.encode!(@install))
      assert hit["input_schema"] == @input
      assert hit["result_schema"] == @result
      refute response.resp_body =~ "private-profile"
      refute response.resp_body =~ "Fixture"
    end

    assert Repo.aggregate(Execution, :count) == 0
  end

  test "hidden exact matches behave like absent IDs and cannot displace visible hits", %{key: key} do
    register(%{@install | operation_id: "package.admin", description: "Install install install"})
    assert page(key, "package.admin") == page(key, "package.absent")
    assert %{"results" => [], "truncated" => false} = page(key, "package.admin")

    assert %{"results" => [%{"operation_id" => "package.install"}], "truncated" => false} =
             page(key, "install", 1)

    grant(["package.admin"])
    assert %{"results" => []} = page(key, "package.install")
    assert %{"results" => [_]} = page(key, "package.admin")
    Registry.withdraw("package.admin")
    assert %{"results" => []} = page(key, "package.admin")
  end

  test "signed caller, target and complete resource grant determine discovery", %{key: key} do
    for changes <- [%{"principal" => "other"}, %{"scopes" => ["catalog.read"]}] do
      assert %{"operations" => []} = json_response(catalog(key, changes), 200)

      assert %{"results" => []} =
               json_response(search(key, %{"query" => "git"}, changes), 200)
    end

    grant(["package.install"], %{})
    assert %{"operations" => []} = json_response(catalog(key), 200)
    grant(["package.install"], %{"profile" => "private-profile"}, "other")
    assert %{"results" => []} = page(key, "install")
    Application.delete_env(:exos, Dispatcher)
    assert %{"results" => []} = page(key, "install")
  end

  test "registry changes refresh the verified document and preserve ExOS IDs", %{key: key} do
    assert %{"results" => [_]} = page(key, "git")
    Registry.withdraw("package.install")
    assert %{"results" => []} = page(key, "git")
    id = "package.second-choice"
    register(%{@install | operation_id: id} |> Map.delete(:usage))
    grant([id])
    assert %{"results" => [%{"operation_id" => ^id, "usage" => usage}]} = page(key, id)
    assert usage =~ "approval"
    refute Capability.valid?(%{@install | usage: " "})
    refute Capability.valid?(%{@install | usage: String.duplicate("a", 2049)})
    refute Capability.valid?(Map.put(@install, :binding, "private"))
  end

  test "limits are applied after filtering and never split a contract", %{key: key} do
    ids = for i <- 1..12, do: "package.install_#{i}"
    for id <- ids, do: register(%{@install | operation_id: id})
    grant(ids)
    assert %{"results" => hits, "truncated" => true} = page(key, "install", 10)
    assert length(hits) == 10
    assert Enum.all?(hits, &(&1["input_schema"] == @input))

    one = page(key, "install", 1)
    ExOS.DataCase.dispatch_limits(%{max_output_bytes: byte_size(Jason.encode!(one))})
    assert page(key, "install", 10) == one
    ExOS.DataCase.dispatch_limits(%{max_output_bytes: 1})

    assert %{"error" => %{"code" => "limit_exceeded"}} =
             json_response(search(key, %{"query" => "install"}), 413)

    assert %{"error" => %{"code" => "limit_exceeded"}} = json_response(catalog(key), 413)
  end

  test "a fresh delivery is required and accepted clock skew cannot extend discovery", %{key: key} do
    conn = delivery(key, "GET", "/catalog", "", %{})
    assert json_response(get(conn, "/catalog"), 200)

    assert %{"error" => %{"code" => "assertion_replayed"}} =
             json_response(get(conn, "/catalog"), 401)

    expired = %{"issued_at" => now() - 10_000, "deadline" => now() - 1_000}

    assert %{"error" => %{"code" => "assertion_expired"}} =
             json_response(catalog(key, expired), 401)

    assert %{"error" => %{"code" => "assertion_expired"}} =
             json_response(search(key, %{"query" => "git"}, expired), 401)
  end

  test "discovery recovers after index restart without persisting caller visibility", %{key: key} do
    assert %{"results" => [_]} = page(key, "git")
    :ok = Supervisor.terminate_child(ExOS.Supervisor, ExOS.Catalog)

    try do
      assert %{"error" => %{"code" => "catalog_unavailable"}} = json_response(catalog(key), 503)
    after
      {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, ExOS.Catalog)
    end

    assert %{"results" => [_]} = page(key, "git")
    assert %{"operations" => []} = json_response(catalog(key, %{"principal" => "other"}), 200)
  end

  test "only verified requests with supported versions and bounded input are accepted", %{
    key: key
  } do
    assert json_response(get(build_conn(), "/catalog"), 400)
    assert json_response(post(build_conn(), "/catalog/search", %{}), 400)
    assert json_response(catalog(key, %{"api_version" => "2"}), 400)
    assert json_response(catalog(key, %{"generation" => 7}), 400)

    for changes <- [%{"api_version" => "2"}, %{"api_version" => nil}, %{"generation" => 7}] do
      assert %{"error" => %{"code" => "unsupported_execution_api"}} =
               json_response(search(key, %{"query" => "git"}, changes), 400)
    end

    for body <- [
          %{},
          %{"query" => 42},
          %{"query" => "  "},
          %{"query" => "***"},
          %{"query" => String.duplicate("x", 257)},
          %{"query" => String.duplicate("x ", 17)},
          %{"query" => "x", "limit" => 0},
          %{"query" => "x", "limit" => 11},
          %{"query" => "x", "limit" => 1.5},
          %{"query" => "x", "principal" => "owner"}
        ] do
      assert %{"error" => %{"code" => "invalid_search"}} = json_response(search(key, body), 400)
    end
  end

  defp register(descriptor) do
    Process.put(:catalog_descriptor, descriptor)
    assert :ok = Registry.register(Fixture)
    on_exit(fn -> Registry.withdraw(descriptor.operation_id) end)
  end

  defp grant(ids, resources \\ %{"profile" => "private-profile"}, target \\ host_id()) do
    grants =
      Map.new(ids, fn id ->
        {{"macus", "owner", target, id, "2"}, [%{resources: resources, permissions: @scopes}]}
      end)

    Application.put_env(:exos, Dispatcher, grants)
  end

  defp page(key, query, limit \\ 5) do
    key |> search(%{"query" => query, "limit" => limit}) |> json_response(200)
  end

  defp catalog(key, changes \\ %{}) do
    key |> delivery("GET", "/catalog", "", changes) |> get("/catalog")
  end

  defp search(key, body, changes \\ %{}) do
    bytes = body |> Map.put_new("nonce", nonce()) |> Jason.encode!()
    changes = Map.put_new(changes, "api_version", "1")
    key |> delivery("POST", "/catalog/search", bytes, changes) |> post("/catalog/search", bytes)
  end

  defp delivery(key, method, path, bytes, changes) do
    headers = if bytes == "", do: [], else: [{"content-type", "application/json"}]

    payload =
      claims(%{
        "scopes" => @scopes,
        "host" => "macus.internal",
        "path" => path,
        "method" => method,
        "headers_sha256" => Headers.sha256(headers),
        "body" => %{
          "length" => byte_size(bytes),
          "sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
        }
      })
      |> Map.merge(changes)
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Map.new()

    signed = Assertion.sign(payload, key)

    conn =
      build_conn() |> Map.put(:host, payload["host"]) |> put_req_header("exos-assertion", signed)

    conn = Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)

    admitted =
      conn
      |> put_req_header("x-forwarded-host", payload["host"])
      |> put_req_header("x-forwarded-method", method)
      |> put_req_header("x-forwarded-uri", path)
      |> get("/admission")

    assert admitted.status == 204
    [sequence] = get_resp_header(admitted, "exos-journal-sequence")

    conn
    |> put_req_header("exos-journal-sequence", sequence)
    |> put_req_header("exos-principal", "owner")
    |> put_req_header("content-length", to_string(byte_size(bytes)))
  end
end
