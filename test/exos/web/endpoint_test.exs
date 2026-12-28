defmodule ExOS.Web.EndpointTest do
  use ExOS.DataCase

  alias ExOS.Admission.Error
  alias ExOS.{Assertion, CanonicalJSON, Dispatcher, GatewayReadFixture, StateDirectory}
  alias ExOS.Assertion.Headers
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.Entry
  alias ExOS.Web.{Endpoint, GatewaySocket}

  @submission Jason.encode!(%{
                "dispatch_id" => "gateway-test",
                "nonce" => "bm9uY2Utbm9uY2Utbm9uYw",
                "steps" => [
                  %{
                    "step_id" => "read",
                    "operation_id" => "fixture.read",
                    "contract_version" => "1",
                    "input" => GatewayReadFixture.input()
                  }
                ]
              })

  setup do
    dir = Path.join(System.tmp_dir!(), "exos-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, path: Path.join(dir, "http.sock")}
  end

  test "the endpoint serves the gateway API on a Unix socket", %{path: path} do
    :ok = StateDirectory.prepare_socket(path)
    assert {:ok, %File.Stat{mode: mode}} = File.stat(Path.dirname(path))
    assert Bitwise.band(mode, 0o777) == 0o700

    start_listener(path)

    :ok = StateDirectory.secure_socket(path, 0o660)
    assert {:ok, %File.Stat{mode: socket_mode}} = File.stat(path)
    assert Bitwise.band(socket_mode, 0o777) == 0o660

    refused(exchange(path, "GET /admission", [], ""), :keys_unavailable)
  end

  test "Bandit admits exactly 20,480 bytes and forwards one extra byte for typed refusal", %{
    path: path
  } do
    {public, private} = keypair()
    :ok = Keys.put(seed(public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    :ok = StateDirectory.prepare_socket(path)

    start_listener(path)

    # 20,480 minus "v1.", a dot and 4,412 signature characters leaves
    # 16,064 base64url characters for a 12,048-byte canonical payload.
    uri = "/" <> String.duplicate("x", 8191)
    base = claims(%{"path" => uri, "scopes" => ["docker.engine", ""]})
    padding = String.duplicate("z", 12_048 - byte_size(CanonicalJSON.encode!(base)))
    signed = Assertion.sign(%{base | "scopes" => ["docker.engine", padding]}, private)
    assert byte_size(signed) == 20_480
    assert {204, _, ""} = admission(path, uri, signed)
    refused(admission(path, uri, signed <> "A"), :assertion_malformed)

    # One byte more is never valid base64url. This one is, and its signature too.
    larger = Assertion.sign(%{base | "scopes" => ["docker.engine", padding <> "z"]}, private)
    assert byte_size(larger) == 20_482
    refused(admission(path, uri, larger), :assertion_malformed)
  end

  describe "gateway admission over the private listener" do
    setup %{path: path} do
      :ok = StateDirectory.prepare_socket(path)
      seed_file = Path.join(Path.dirname(path), "seed.json")
      {public, private} = keypair()
      initial = {"k1", public, %{}}
      write_seed(seed_file, [initial])

      # Give the running endpoint a file-backed key store just for this test.
      :ok = Supervisor.terminate_child(ExOS.Supervisor, Keys)
      on_exit(fn -> {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Keys) end)
      start_supervised!({Keys, seed_file: seed_file})
      start_listener(path)
      :ok = StateDirectory.secure_socket(path, 0o660)
      {:ok, key: private, seed_file: seed_file, initial: initial}
    end

    test "a signed request reaches its authorized context once", %{path: path, key: key} do
      GatewayReadFixture.install()

      caller = %{
        gateway: "macus",
        principal: "owner",
        target: host_id(),
        scopes: GatewayReadFixture.scopes()
      }

      input = GatewayReadFixture.input()

      assert {:ok, %{result: result, correlation_id: local_id}} =
               Dispatcher.dispatch(caller, "fixture.read", "1", input)

      assert_received {:read, %{correlation_id: ^local_id} = context, ^input}
      signed = sign_submission(key)
      {204, headers, ""} = admit(path, signed)
      assert headers["exos-principal"] == "owner"
      assert headers["exos-gateway"] == "macus"
      assert headers["exos-target"] == host_id()
      sequence = Map.fetch!(headers, "exos-journal-sequence")

      delivery = [
        {"exos-assertion", signed},
        {"exos-journal-sequence", sequence},
        {"exos-principal", "untrusted"}
      ]

      assert {202, _, body} = exchange(path, "POST /executions", delivery, @submission)

      assert %{
               "stage" => "succeeded",
               "execution_id" => id,
               "result" => ^result,
               "correlation_id" => id
             } = Jason.decode!(body)

      refute id == local_id
      expected = %{context | correlation_id: id}
      assert_received {:read, ^expected, ^input}
      assert Repo.get!(Execution, id).principal == "owner"
      refused(admit(path, signed), :assertion_replayed)
      refused(exchange(path, "POST /executions", delivery, @submission), :assertion_replayed)
      refute_received {:read, _, _}
      assert Repo.aggregate(Execution, :count) == 1
    end

    test "missing, unknown, malformed, invalid and expired credentials reveal no host data",
         %{path: path, key: key} do
      {_, other_key} = keypair()
      expired = %{"issued_at" => now() - 120_000, "deadline" => now() - 60_000}
      refused(admit(path, nil), :assertion_missing)
      refused(admit(path, "bad"), :assertion_malformed)
      refused(admit(path, sign_submission(key, %{"gateway" => "other"})), :unknown_key)
      refused(admit(path, sign_submission(other_key)), :signature_invalid)
      refused(admit(path, sign_submission(key, expired)), :assertion_expired)

      refused(
        exchange(
          path,
          "POST /executions",
          [{"exos-assertion", sign_submission(key)}],
          @submission
        ),
        :forwarded_request_invalid
      )

      assert Repo.aggregate(Execution, :count) == 0
      assert [%Entry{kind: "refusal"}] = Repo.all(Entry)
    end

    test "rotation accepts both keys during overlap and revokes pending deliveries",
         %{path: path, key: old, initial: initial, seed_file: file} do
      {public, new} = keypair()
      replacement = {"k2", public, %{"not_before" => now() - 1_000}}
      write_seed(file, [initial, replacement])
      assert {:ok, _} = Keys.reload()
      signed = sign_submission(old)
      {204, headers, ""} = admit(path, signed)
      assert {204, _, ""} = admit(path, sign_submission(new, %{"key_id" => "k2"}))

      write_seed(file, [replacement])
      assert {:ok, _} = Keys.reload()
      refused(admit(path, sign_submission(old)), :unknown_key)

      delivery = [
        {"exos-assertion", signed},
        {"exos-journal-sequence", headers["exos-journal-sequence"]}
      ]

      refused(exchange(path, "POST /executions", delivery, @submission), :unknown_key)
      assert {204, _, ""} = admit(path, sign_submission(new, %{"key_id" => "k2"}))

      File.write!(file, "{}")
      assert {:error, :invalid} = Keys.reload()
      refused(admit(path, sign_submission(new, %{"key_id" => "k2"})), :keys_unavailable)
    end

    test "direct MCP requests are unknown routes even with malformed JSON", %{path: path} do
      headers = [{"accept", "application/json, text/event-stream"}]
      initialize = ~s({"jsonrpc":"2.0","method":"initialize","id":1})

      for {method, bytes} <- [{"GET", ""}, {"POST", initialize}, {"POST", "{"}] do
        assert {404, response, body} = exchange(path, method <> " /mcp", headers, bytes)
        refute Map.has_key?(response, "mcp-session-id")

        assert Jason.decode!(body) == %{
                 "error" => %{
                   "code" => "unknown_route",
                   "message" => "Not Found",
                   "retryable" => false
                 }
               }

        no_identity(response)
      end

      assert Repo.aggregate(Entry, :count) == 0
    end
  end

  defp write_seed(file, keys) do
    {reader, _} = reader()
    overrides = %{"reader" => ExOS.SealReader.document(reader)}
    File.write!(file, Jason.encode!(seed_document([{"macus", keys}], overrides)))
  end

  defp sign_submission(key, overrides \\ %{}) do
    claims(%{
      "method" => "POST",
      "host" => "macus.internal",
      "path" => "/executions",
      "api_version" => "1",
      "scopes" => GatewayReadFixture.scopes(),
      "headers_sha256" => Headers.sha256([{"content-type", "application/json"}]),
      "body" => %{
        "length" => byte_size(@submission),
        "sha256" => Base.encode16(:crypto.hash(:sha256, @submission), case: :lower)
      }
    })
    |> Map.merge(overrides)
    |> Assertion.sign(key)
  end

  defp admit(path, signed) do
    headers = [
      {"content-type", "application/json"},
      {"x-forwarded-method", "POST"},
      {"x-forwarded-host", "macus.internal"},
      {"x-forwarded-uri", "/executions"}
    ]

    headers = if signed, do: [{"exos-assertion", signed} | headers], else: headers
    exchange(path, "GET /admission", headers, "")
  end

  defp refused({status, headers, body}, code) do
    error = Error.new(code)
    assert status == Error.status(error)
    decoded = Jason.decode!(body)
    assert decoded == Error.to_map(error)
    assert Map.keys(decoded["error"]) |> Enum.sort() == ~w(code message retryable)
    no_identity(headers)
  end

  defp no_identity(headers) do
    refute Enum.any?(Map.keys(headers), &String.starts_with?(&1, "exos-"))
    refute Map.has_key?(headers, "location")
  end

  defp exchange(path, request, headers, body) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        request,
        " HTTP/1.1\r\nhost: macus.internal\r\nconnection: close\r\n",
        if(body == "", do: "", else: "content-type: application/json\r\n"),
        "content-length: ",
        to_string(byte_size(body)),
        "\r\n",
        Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end),
        "\r\n",
        body
      ])

    [head, data] = :binary.split(recv_all(socket, ""), "\r\n\r\n")
    ["HTTP/1.1 " <> status | fields] = String.split(head, "\r\n")
    {code, _} = Integer.parse(status)

    response =
      Map.new(fields, fn field ->
        [name, value] = String.split(field, ": ", parts: 2)
        {String.downcase(name), value}
      end)

    {code, response, data}
  end

  defp start_listener(path) do
    opts =
      Keyword.merge(Endpoint.config(:http),
        plug: Endpoint,
        ip: {:local, path},
        port: 0,
        startup_log: false
      )

    start_supervised!({Bandit, opts})
  end

  defp admission(path, uri, signed) do
    headers = [
      {"x-forwarded-method", "GET"},
      {"x-forwarded-host", "docker.macus.internal"},
      {"x-forwarded-uri", uri},
      {"exos-assertion", signed}
    ]

    exchange(path, "GET /admission", headers, "")
  end

  test "a socket in use by a running instance is refused", %{path: path} do
    File.mkdir_p!(Path.dirname(path))
    {:ok, listener} = :gen_tcp.listen(0, ifaddr: {:local, path})
    on_exit(fn -> :gen_tcp.close(listener) end)
    assert StateDirectory.prepare_socket(path) == {:error, {:socket_in_use, path}}
    assert File.exists?(path)
  end

  test "a stale socket is removed but another file is refused", %{path: path} do
    File.mkdir_p!(Path.dirname(path))
    {:ok, listener} = :gen_tcp.listen(0, ifaddr: {:local, path})
    :gen_tcp.close(listener)
    assert {:ok, %File.Stat{type: :other}} = File.lstat(path)
    assert :ok = StateDirectory.prepare_socket(path)
    refute File.exists?(path)

    File.write!(path, "not a socket")
    assert StateDirectory.prepare_socket(path) == {:error, {:not_a_socket, path}}
    assert File.read!(path) == "not a socket"
  end

  test "a private state directory is required when configured" do
    dir = Path.join(System.tmp_dir!(), "exos-state-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    database = Path.join(dir, "exos.db")
    assert :ok = StateDirectory.prepare_database(database, true)
    assert {:ok, %File.Stat{mode: mode}} = File.stat(database)
    assert Bitwise.band(mode, 0o777) == 0o600

    File.chmod!(database, 0o644)

    assert StateDirectory.prepare_database(database, true) ==
             {:error, {:unsafe_database_file, database}}

    File.chmod!(database, 0o600)

    File.chmod!(dir, 0o755)

    assert StateDirectory.prepare_database(Path.join(dir, "exos.db"), true) ==
             {:error, {:unsafe_state_directory, dir}}

    assert :ok = StateDirectory.prepare_database(Path.join(dir, "exos.db"), false)
  end

  test "the socket refuses connections without a verified upgrade" do
    assert GatewaySocket.connect(%{}, %Phoenix.Socket{}, %{}) == {:error, :unauthorized}

    assert GatewaySocket.connect(%{"upgrade" => %{}}, %Phoenix.Socket{}, %{}) ==
             {:error, :unauthorized}
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end
end
