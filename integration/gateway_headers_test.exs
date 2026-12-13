# Run after compiling the Macus server in MIX_ENV=test. Keep Cowboy outside
# the core release. This fixture exercises the proposed provider listener.
# MACUS_SERVER=/path/to/macus/server mise exec caddy@2.7.5 -- mix test integration/gateway_headers_test.exs
server = System.fetch_env!("MACUS_SERVER")

for dep <- ~w(ranch cowlib cowboy) do
  true = Code.prepend_path(Path.join([server, "_build/test/lib", dep, "ebin"]))
end

Code.require_file("lib/macus/exos/signer.ex", server)

defmodule ExOS.GatewayHeadersTest do
  use ExOS.DataCase

  alias ExOS.Gateway.Keys
  alias ExOS.Web.Endpoint
  alias Macus.ExOS.Signer

  defmodule Provider do
    def init(req, test) do
      headers = :cowboy_req.headers(req)
      send(test, {:provider, headers})
      {:ok, :cowboy_req.reply(204, req), test}
    end
  end

  test "Macus to Caddy forward_auth to Bandit and Cowboy at the assertion limit" do
    {public, key} = keypair()
    :ok = Keys.put(seed(public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)

    assert File.read!("test/fixtures/gateway-assertion-v1.json") ==
             File.read!(
               Path.join(
                 System.fetch_env!("MACUS_SERVER"),
                 "test/fixtures/gateway-assertion-v1.json"
               )
             )

    dir = Path.join("/tmp", "exos-" <> assertion_id())
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    core = Path.join(dir, "core.sock")
    router = Path.join(dir, "router.sock")
    provider = Path.join(dir, "provider.sock")

    opts =
      Keyword.merge(Endpoint.config(:http),
        plug: Endpoint,
        ip: {:local, core},
        port: 0,
        startup_log: false
      )

    start_supervised!({Bandit, opts})
    {:ok, _} = Application.ensure_all_started(:cowboy)
    routes = :cowboy_router.compile([{:_, [{:_, Provider, self()}]}])

    {:ok, _} =
      :cowboy.start_clear(__MODULE__, %{socket_opts: [ip: {:local, provider}, port: 0]}, %{
        env: %{dispatch: routes},
        max_request_line_length: 8_256,
        max_header_value_length: 20_480
      })

    on_exit(fn -> :cowboy.stop_listener(__MODULE__) end)
    port = start_router(dir, router, core, provider)

    try do
      wait_for_socket(port, router, 150)
      exercise_limits(router, key, "/containers/json?all=1")
      exercise_limits(router, key, "/" <> String.duplicate("x", 8191))
    after
      case Port.info(port, :os_pid) do
        {:os_pid, pid} ->
          System.cmd("kill", ["-TERM", Integer.to_string(pid)])

          receive do
            {^port, {:exit_status, _}} -> :ok
          after
            2_000 -> flunk("Caddy did not stop")
          end

        nil ->
          :ok
      end
    end
  end

  defp exercise_limits(router, key, uri) do
    metadata = claims(%{"path" => uri, "scopes" => ["docker.engine", ""]})
    padding = String.duplicate("z", 12_048 - byte_size(ExOS.CanonicalJSON.encode!(metadata)))

    claims =
      %{metadata | "scopes" => ["docker.engine", padding]} |> Map.drop(["body", "headers_sha256"])

    headers = [{"if-match", "opaque"}]
    {:ok, header, nil} = Signer.sign(key, claims, headers, "")
    assert byte_size(header) == 20_480
    too_large = %{claims | "scopes" => ["docker.engine", padding <> "z"]}
    assert {:error, :assertion_too_large} = Signer.sign(key, too_large, headers, "")

    mismatch = request_router(router, "/different", header)
    assert mismatch =~ "HTTP/1.1 403"
    assert mismatch =~ "request_mismatch"
    refute_received {:provider, _}

    success = request_router(router, uri, header)
    assert success =~ "HTTP/1.1 204"

    assert_receive {:provider,
                    %{
                      "exos-assertion" => ^header,
                      "exos-principal" => "owner",
                      "if-match" => "opaque",
                      "exos-journal-sequence" => sequence
                    }}

    assert String.to_integer(sequence) > 0
    replay = request_router(router, uri, header)
    assert replay =~ "HTTP/1.1 401"
    assert replay =~ "assertion_replayed"
    refused = request_router(router, uri, header <> "A")
    assert refused =~ "HTTP/1.1 401"
    assert refused =~ "assertion_malformed"
    refute_received {:provider, _}
  end

  defp start_router(dir, router, core, provider) do
    config = Path.join(dir, "Caddyfile")

    File.write!(config, """
    {
      admin off
      auto_https off
      persist_config off
    }
    :80 {
      bind unix/#{router}
      request_header -X-Forwarded-Host
      forward_auth unix/#{core} {
        uri /admission
        # Caddy 2.7.5 omits this on the Unix listener without an explicit override.
        header_up X-Forwarded-Host {http.request.hostport}
        copy_headers Exos-Principal Exos-Journal-Sequence
      }
      reverse_proxy unix/#{provider}
    }
    """)

    Port.open(
      {:spawn_executable, System.find_executable("caddy")},
      [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        env: [{~c"XDG_DATA_HOME", String.to_charlist(dir)}, {~c"HOME", String.to_charlist(dir)}],
        args: ["run", "--config", config]
      ]
    )
  end

  defp wait_for_socket(_, _, 0), do: flunk("Caddy did not start")

  defp wait_for_socket(port, path, remaining) do
    unless File.exists?(path) do
      receive do
        {^port, {:exit_status, status}} ->
          flunk("Caddy exited with #{status}")

        {^port, {:data, _}} ->
          wait_for_socket(port, path, remaining - 1)
      after
        20 -> wait_for_socket(port, path, remaining - 1)
      end
    end
  end

  defp request_router(router, uri, header) do
    {:ok, socket} = :gen_tcp.connect({:local, router}, 0, [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        "GET ",
        uri,
        " HTTP/1.1\r\nHost: docker.macus.internal\r\n",
        "Connection: close\r\nAccept: application/octet-stream\r\nIf-Match: opaque\r\n",
        "X-Forwarded-Host: forged.invalid\r\nExos-Principal: forged\r\nExos-Assertion: ",
        header,
        "\r\n\r\n"
      ])

    read(socket, "")
  end

  defp read(socket, bytes) do
    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, chunk} -> read(socket, bytes <> chunk)
      {:error, :closed} -> bytes
    end
  end
end
