defmodule ExOS.IncusAccess.ControlTest do
  # It captures the log, and the program has names that exist once.
  use ExUnit.Case, async: false

  import Bitwise
  import ExOS.IncusAccess.Machine
  import ExUnit.CaptureLog

  alias ExOS.IncusAccess.{Application, Control, Keeper, Listener, Lists, Removal}
  alias ExOS.IncusAccess.ScriptedIncus, as: Incus

  @fields ~w(state start reason revision generation certificate projects skipped corrected)

  setup do
    {:ok, m: new()}
  end

  # The keeper and its socket, as they run on a machine.
  defp serve(m, changes \\ %{}) do
    options = Map.merge(m.options, changes)
    start_supervised!(%{id: :program, start: {Application, :start_program, [options]}})
    Map.put(m, :keeper, Process.whereis(Keeper))
  end

  # Sends exactly these bytes and returns the status and the body, or nil if nobody answers.
  defp raw(m, bytes) do
    {:ok, socket} =
      :gen_tcp.connect({:local, m.options.control}, 0, [:binary, active: false, packet: :raw])

    _ = :gen_tcp.send(socket, bytes)
    text = read(socket, "")
    :gen_tcp.close(socket)

    case String.split(text, "\r\n\r\n", parts: 2) do
      ["HTTP/1.1 " <> <<status::binary-size(3)>> <> _, body] ->
        {String.to_integer(status), if(body != "", do: JSON.decode!(body))}

      _ ->
        nil
    end
  end

  defp read(socket, text) do
    case :gen_tcp.recv(socket, 0, 30_000) do
      {:ok, more} -> read(socket, text <> more)
      {:error, reason} when reason != :timeout -> text
    end
  end

  defp request(m, method, path, body \\ ""),
    do:
      raw(
        m,
        "#{method} #{path} HTTP/1.1\r\nhost: x\r\ncontent-length: #{byte_size(body)}\r\n\r\n#{body}"
      )

  describe "the socket" do
    test "answers with exactly the fields and forms of the contract", %{m: m} do
      m = serve(m)
      assert {200, waiting} = request(m, "GET", "/status")
      assert %{"state" => "waiting", "projects" => [], "skipped" => []} = waiting
      assert Enum.sort(Map.keys(waiting)) == ~w(projects skipped start state)

      projects = ["agents", "default", "none"]
      list = signed(m, %{"projects" => projects})
      assert {200, %{"state" => "ready"} = ready} = request(m, "PUT", "/list", list)

      assert ready["skipped"] == [
               %{"project" => "default", "reason" => "unrestricted"},
               %{"project" => "none", "reason" => "missing"}
             ]

      assert %{"revision" => 12, "generation" => 1, "projects" => ["agents"]} = ready
      assert %{"fingerprint" => <<_::binary-size(64)>>, "generation" => 1} = ready["certificate"]
      assert Enum.sort(Map.keys(ready["certificate"])) == ~w(fingerprint generation not_after)
      assert ready["start"] == waiting["start"]

      Incus.edit(m.incus, own(m)["fingerprint"], %{"restricted" => false})
      compare(m)
      assert {200, corrected} = request(m, "GET", "/status")
      assert corrected["corrected"] == %{"at" => Lists.now(), "kind" => "restricted"}
      Incus.edit(m.incus, own(m)["fingerprint"], nil)
      compare(m)
      assert {200, refused} = request(m, "GET", "/status")
      assert %{"state" => "refused", "reason" => "entry_removed"} = refused
      assert Enum.sort(Map.keys(refused)) == Enum.sort(@fields)
      refute nil in Map.values(refused)
    end

    test "is for root only, whatever the directory allows", %{m: m} do
      m = serve(m)
      assert (File.stat!(m.options.control).mode &&& 0o777) == 0o600

      other = Path.join(m.options.runtime, "other.sock")
      options = [socket: other, keeper: m.keeper, peer: m.options.owner + 1, ref: :other]
      start_supervised!({Control, options})
      other = put_in(m.options.control, other)

      log =
        capture_log(fn ->
          assert request(other, "GET", "/status") == nil
          assert request(other, "PUT", "/list", signed(m)) == nil
        end)

      assert log =~ "Refused a user on the control socket: #{m.options.owner}"
      assert %{state: "waiting"} = status(m)
    end

    test "refuses a list with the code that says why, and changes nothing", %{m: m} do
      m = serve(m)
      {stranger, _} = Lists.key("k1")
      start = status(m).start

      for {list, code} <- [
            {"nonsense", "list_malformed"},
            {"", "list_malformed"},
            {signed(m) <> "\n", "list_malformed"},
            {Lists.signed(stranger, %{"start" => start}), "signature_invalid"},
            {signed(m, %{"target" => "other"}), "wrong_target"},
            {signed(m, %{"start" => String.duplicate("0", 32)}), "wrong_start"}
          ] do
        assert {422, %{"error" => ^code}} = request(m, "PUT", "/list", list)
      end

      assert own(m) == nil
      list = signed(m, %{"revision" => 20, "generation" => 3})
      assert {200, before} = request(m, "PUT", "/list", list)

      for {changes, code} <- [
            {%{"revision" => 19, "generation" => 3}, "old_revision"},
            {%{"revision" => 21, "generation" => 2}, "old_generation"},
            {%{"revision" => 20, "generation" => 3, "projects" => []}, "revision_conflict"}
          ] do
        assert {422, %{"error" => ^code}} = request(m, "PUT", "/list", signed(m, changes))
      end

      assert request(m, "GET", "/status") == {200, before}
    end

    test "refuses a body that is too long or has no length", %{m: m} do
      m = serve(m)
      list = signed(m)
      long = String.duplicate("a", 65_537)
      assert {422, %{"error" => "list_malformed"}} = request(m, "PUT", "/list", long)

      chunked = "#{Integer.to_string(byte_size(list), 16)}\r\n#{list}\r\n0\r\n\r\n"
      head = "PUT /list HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n"
      assert {422, %{"error" => "list_malformed"}} = raw(m, head <> chunked)
      assert %{state: "waiting"} = status(m)
    end

    test "knows no other path and no other method", %{m: m} do
      m = serve(m)

      for {method, path, status} <- [
            {"PUT", "/status", 405},
            {"DELETE", "/list", 405},
            {"GET", "/list", 405},
            {"POST", "/list", 405},
            {"GET", "/", 404},
            {"GET", "/status/x", 404},
            {"GET", "/1.0", 404}
          ],
          do: assert({^status, nil} = request(m, method, path, ""))

      assert Incus.writes(m.incus) == []
    end

    test "answers while Incus does not", %{m: m} do
      m = serve(m)
      test = self()

      Incus.hook(m.incus, fn method, _ ->
        if method == "POST" do
          send(test, {:waits, self()})
          receive do: (:go -> :ok)
        else
          :ok
        end
      end)

      list = signed(m)
      put = Task.async(fn -> request(m, "PUT", "/list", list) end)
      assert_receive {:waits, waiting}, 5_000
      assert {200, status} = request(m, "GET", "/status")
      assert %{"state" => "refused", "reason" => "incus_unavailable", "revision" => 12} = status
      Incus.hook(m.incus, fn _, _ -> :ok end)
      send(waiting, :go)
      assert {200, %{"state" => "ready"}} = Task.await(put, 30_000)
    end

    test "of a run before is replaced, and a file in its place is not", %{m: m} do
      # A killed program leaves its socket.
      {:ok, left} = :gen_tcp.listen(0, ip: {:local, m.options.control})
      :gen_tcp.close(left)
      assert File.exists?(m.options.control)
      m = serve(m)
      assert {200, _} = request(m, "GET", "/status")
      stop_supervised!(:program)

      File.rm(m.options.control)
      File.write!(m.options.control, "somebody's")
      options = [socket: m.options.control, keeper: self(), peer: 0, ref: :file]
      assert Control.listen(options) == {:error, :not_a_socket}
      assert File.read!(m.options.control) == "somebody's"
    end

    test "is served by one program only, and nothing is removed while it is", %{m: m} do
      m = serve(m)
      assert {200, _} = request(m, "PUT", "/list", signed(m))
      options = [socket: m.options.control, keeper: self(), peer: 0, ref: :second]
      assert Control.listen(options) == {:error, :in_use}

      before = {own(m), File.ls!(m.options.directory), handover(m)}
      assert Removal.run(m.options) == {:error, :running}
      assert {own(m), File.ls!(m.options.directory), handover(m)} == before

      stop_supervised!(:program)
      # Erlang can close the socket a moment after its owner has ended.
      wait_for(fn -> not Control.served?(m.options.control) end)
      assert Removal.run(m.options) == :ok
      assert own(m) == nil
    end
  end

  describe "the seed" do
    test "without the gateway lets no list count and takes the projects away", %{m: m} do
      m = serve(m)
      list = signed(m)
      assert {200, %{"state" => "ready"}} = request(m, "PUT", "/list", list)
      {_, other} = Lists.key("k1")
      right = File.read!(m.options.seed)
      seed(m, [{"other", [other]}])

      assert {503, %{"error" => "no_authority"}} = request(m, "PUT", "/list", list)
      status = compare(m)
      assert %{state: "refused", reason: :no_authority, projects: []} = status
      assert own(m)["projects"] == []

      File.rm!(m.options.seed)
      assert %{reason: :no_authority} = compare(m)
      File.write!(m.options.seed, right)
      assert %{state: "ready", projects: ["agents"]} = compare(m)
    end
  end

  describe "the listener" do
    defp refused(m, reason) do
      assert %{state: "refused", reason: ^reason} = status(m)
      m
    end

    test "at another address or port than the provider will use is a conflict", %{m: m} do
      m = start(m)
      assert {:ok, %{state: "ready"}} = put(m)
      %{address: "127.0.0.1:" <> port} = Incus.get(m.incus)

      for address <- [
            "127.0.0.2:#{port}",
            "127.0.0.1:1",
            "[::1]:#{port}",
            "[::1]",
            "127.0.0.1",
            ":1"
          ] do
        Incus.change(m.incus, &%{&1 | address: address})
        compare(m)
        refused(m, :listener_conflict)
        assert handover(m) == nil
      end

      for address <- [":#{port}", "0.0.0.0:#{port}", "[::]:#{port}", "127.0.0.1:#{port}"] do
        Incus.change(m.incus, &%{&1 | address: address})
        assert %{state: "ready"} = compare(m)
        assert handover(m)
      end

      # It only ever looks at the configuration of Incus.
      assert Enum.all?(Incus.writes(m.incus), fn {_, path, _} -> path =~ "/1.0/certificates" end)
    end

    test "elsewhere is a conflict too if the address of Incus has no port" do
      for {url, address} <- [
            {"https://127.0.0.1:8444", "127.0.0.1"},
            {"https://[::1]:8444", "[::1]"},
            {"https://127.0.0.1:8443", "[::1]"},
            {"https://[::1]:8443", "127.0.0.1"}
          ],
          do: assert(Listener.check(url, address, "none") == {:error, :listener_conflict})
    end

    test "of another program is not shown to the provider", %{m: m} do
      tls =
        :public_key.pkix_test_root_cert(~c"other",
          key: {:namedCurve, :secp384r1},
          digest: :sha384
        )

      m = start(m)
      assert {:ok, %{state: "ready"}} = put(m)
      right = Incus.get(m.incus).fingerprint
      # The certificate on the Unix socket is another one than on the address.
      Incus.change(m.incus, &%{&1 | fingerprint: Incus.fingerprint(tls.cert)})
      compare(m)
      refused(m, :listener_unavailable)
      assert handover(m) == nil
      Incus.change(m.incus, &%{&1 | fingerprint: right})
      assert %{state: "ready"} = compare(m)
      assert handover(m)
    end

    test "that does not answer is asked again, and the provider keeps what it has", %{m: m} do
      m = start(m)
      assert {:ok, %{state: "ready"}} = put(m)
      given = handover(m)

      # A port that nobody listens on.
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)
      Incus.change(m.incus, &%{&1 | address: "127.0.0.1:#{port}"})
      m = restart(m, :program, %{url: "https://127.0.0.1:#{port}"})
      refused(m, :listener_unavailable)
      assert own(m)["projects"] == ["agents"]
      assert handover(m) == given
    end

    test "that nobody set up is unavailable", %{m: m} do
      Incus.change(m.incus, &%{&1 | address: ""})
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)
      m = start(m, %{url: "https://127.0.0.1:#{port}"})
      assert {:ok, _} = put(m)
      refused(m, :listener_unavailable)
      assert handover(m) == nil
    end
  end

  describe "the timers" do
    test "compare again without anybody who asks", %{m: m} do
      m = start(m, %{every: 20, retry: 20})
      put(m)
      Incus.edit(m.incus, own(m)["fingerprint"], %{"projects" => []})
      wait_for(fn -> own(m)["projects"] == ["agents"] end)
      :ok = Incus.stop(m.incus)
      wait_for(fn -> status(m)[:reason] == :incus_unavailable end)
      :ok = Incus.resume(m.incus)
      wait_for(fn -> status(m).state == "ready" end)
    end

    defp wait_for(done?) do
      if not done?.() do
        Process.sleep(5)
        wait_for(done?)
      end
    end
  end

  describe "the settings" do
    @env %{
      "EXOS_INCUS_ACCESS_SOCKET" => "/var/lib/incus/unix.socket",
      "EXOS_INCUS_ACCESS_URL" => "https://127.0.0.1:8443",
      "EXOS_INCUS_ACCESS_AUTHORITY" => "macus",
      "EXOS_SEED_FILE" => "/seed.json",
      "STATE_DIRECTORY" => "/var/lib/exos-incus-access",
      "RUNTIME_DIRECTORY" => "/run/exos-incus-access"
    }

    test "are all needed, and an error shows no other value" do
      assert %{owner: 0, control: "/run/exos-incus-access/control.sock"} =
               Application.options(@env, 0)

      for name <- Map.keys(@env), env <- [Map.delete(@env, name), Map.put(@env, name, "")] do
        error = assert_raise ArgumentError, fn -> Application.options(env, 0) end
        assert error.message == "#{name} is not set"
      end
    end

    test "take only an HTTPS origin as the address of Incus" do
      for url <- ~w(http://a:1 https://a/x https://u:p@a https://a?b https://a#b a:8443 https://) do
        assert_raise ArgumentError, ~r/HTTPS origin/, fn ->
          Application.options(Map.put(@env, "EXOS_INCUS_ACCESS_URL", url), 0)
        end
      end
    end
  end
end
