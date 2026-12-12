defmodule ExOS.Web.EndpointTest do
  use ExUnit.Case, async: false

  alias ExOS.StateDirectory
  alias ExOS.Web.GatewaySocket

  setup do
    dir = Path.join(System.tmp_dir!(), "exos-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, path: Path.join(dir, "http.sock")}
  end

  test "the endpoint serves the gateway API on a Unix socket", %{path: path} do
    :ok = StateDirectory.prepare_socket(path)
    assert {:ok, %File.Stat{mode: mode}} = File.stat(Path.dirname(path))
    assert Bitwise.band(mode, 0o777) == 0o700

    start_supervised!(
      {Bandit, plug: ExOS.Web.Endpoint, ip: {:local, path}, port: 0, startup_log: false}
    )

    :ok = StateDirectory.secure_socket(path, 0o660)
    assert {:ok, %File.Stat{mode: socket_mode}} = File.stat(path)
    assert Bitwise.band(socket_mode, 0o777) == 0o660

    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "GET /admission HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"
      )

    response = recv_all(socket, "")

    # The test configuration provisions no seed, so admission refuses with a typed error.
    assert response =~ "HTTP/1.1 503"
    assert response =~ ~s("code":"keys_unavailable")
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
