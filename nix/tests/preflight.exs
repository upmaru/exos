# The gateway signs outside QEMU. Only this test operator can use the
# guest serial port. The relay checks the expected route and step before
# forwarding the original signed bytes to the release's private socket.
defmodule Exchange do
  def connect() do
    case System.get_env("EXOS_TEST_CHANNEL") do
      nil ->
        []

      address ->
        port =
          Port.open({:spawn_executable, System.fetch_env!("EXOS_TEST_SOCAT")}, [
            :binary,
            :exit_status,
            {:line, 131_072},
            {:args, ["STDIO", address]}
          ])

        Process.put(__MODULE__, port)
        send_frame(%{ready: true})
        %{"public_key" => public} = frame()
        [%{"key_id" => "external", "public_key" => public}]
    end
  end

  def enabled?, do: is_port(Process.get(__MODULE__))

  def relay(path, expected, deliver) do
    ticket = %{dispatch_id: expected[:dispatch_id], pins: Process.delete(:resource_pin)}
    send_frame(ticket)
    %{"assertion" => signature, "body" => bytes, "path" => route} = frame()
    # The external gateway chooses its own nonce.
    {nonce, body} = Map.pop(Jason.decode!(bytes), "nonce")
    expected = expected |> Map.delete(:nonce) |> Jason.encode!() |> Jason.decode!()
    true = route == path and is_binary(nonce) and body == expected
    true = byte_size(signature) <= 16_384 and not String.contains?(signature, ["\r", "\n"])
    {status, body} = deliver.(path, signature, bytes)
    send_frame(%{status: status, body: body})
    {status, body}
  end

  defp send_frame(data), do: Port.command(Process.get(__MODULE__), [Jason.encode!(data), "\n"])

  defp frame do
    port = Process.get(__MODULE__)

    receive do
      {^port, {:data, {:eol, bytes}}} -> Jason.decode!(bytes)
      {^port, {:data, {:noeol, _}}} -> raise "oversized gateway frame"
      {^port, {:exit_status, _}} -> raise "gateway disconnected"
    after
      60_000 -> raise "standalone gateway timed out"
    end
  end
end

# Test-only client of the packaged Unix socket. No MCP or enrolled authority.
defmodule Preflight do
  alias ExOS.{Assertion, Dispatcher, Executions, UUIDv7}
  alias ExOS.Capability.{Approvals, Audit, Registry}
  alias ExOS.Gateway.{Keys, Seed}

  @host "fixture.internal"
  @headers [{"content-type", "application/json"}]

  def start do
    {:ok, key, _} = Teals.MLDSA65.generate_key()
    {:ok, public} = Teals.MLDSA65.public_key(key)
    entry = %{"key_id" => "test", "public_key" => Base.url_encode64(public, padding: false)}

    keys = [entry | Exchange.connect()]

    # Keep the reader key that the release started with.
    {:ok, %{reader: %{public_key: reader}}} = Keys.current()

    document = %{
      "reader" => %{
        "alg" => "X-Wing",
        "public_key" => Base.url_encode64(reader, padding: false)
      },
      "version" => 1,
      "host_id" => "vm",
      "domain" => @host,
      "gateways" => [%{"id" => "local", "keys" => keys}]
    }

    {:ok, seed} = Seed.parse(document)
    :ok = Keys.put(seed)

    if Exchange.enabled?() do
      # Persist only the external public key. The in-guest negative control
      # must have no signing authority on the second boot.
      [^entry, external] = keys
      gateway = %{"id" => "local", "keys" => [external]}
      path = Path.join(System.fetch_env!("EXOS_STATE_DIRECTORY"), "seed.json")
      File.write!(path, Jason.encode!(%{document | "gateways" => [gateway]}), [:exclusive])
    end

    key
  end

  def reconnect do
    # Require the original key loaded by the release from EXOS_SEED_FILE.
    {:ok, seed} = Keys.current()
    {:ok, %{public_key: trusted}} = Seed.key(seed, "local", "external")
    [%{"public_key" => encoded}] = Exchange.connect()
    true = Base.url_decode64!(encoded, padding: false) == trusted
    :external
  end

  def verify_audit(caller, owner, id) do
    operator = %{owner | scopes: ["journal.read"]}
    Application.put_env(:exos, Audit, %{{"local", "owner", "vm"} => operator.scopes})
    {:error, :unavailable} = Audit.lookup(%{caller | scopes: operator.scopes}, id)
    {:ok, [intent, outcome]} = Audit.lookup(operator, id)

    for entry <- [intent, outcome] do
      %{
        gateway: "local",
        principal: "agent",
        target: "vm",
        metadata: %{"operation_id" => "git.clone", "correlation_id" => ^id, "execution_id" => ^id}
      } = entry
    end

    %{kind: "capability_intent", sequence: seq, metadata: %{"decision" => "allow"}} = intent

    %{kind: "capability_outcome", metadata: %{"intent_sequence" => ^seq, "code" => "ok"}} =
      outcome

    IO.puts("preflight operator verified git.clone intent and outcome #{id}")
  end

  # Remove this negative control when the host verifies enrolled policy.
  def check_enrollment(key) do
    {400, %{"error" => %{"code" => "unsupported_execution_api"}}} =
      post(key, "/catalog/search", ["package.search"], %{nonce: nonce(), query: "package.search"}, %{
        "generation" => 1
      })

    IO.puts("preflight enrollment generation refused")
  end

  def discover(key, op, scopes) do
    {200, %{"results" => results}} = post(key, "/catalog/search", scopes, %{nonce: nonce(), query: op})
    results
  end

  # The test operator sets the full allowlist before each phase. A request
  # cannot extend this list or provide its own approval.
  def allow(steps) do
    Application.put_env(:exos, Executions, %{
      {"local", "agent", "vm"} => %{read_own: true, submit: steps}
    })
  end

  def read(key, op, input, permission) do
    [%{"operation_id" => ^op, "contract_version" => version, "effects" => "read_only"}] =
      discover(key, op, [permission])

    {202, %{"stage" => "succeeded", "execution_id" => id, "result" => result}} =
      submit(key, op, version, input, permission)

    {:ok, ^id} = UUIDv7.cast(id)
    IO.puts("preflight signed read #{op} succeeded")
    result
  end

  def refused(key, op, input) do
    if Exchange.enabled?(), do: Process.put(:resource_pin, Map.take(input, ["sha256", "source"]))

    [%{"operation_id" => ^op, "contract_version" => version, "approval" => "required"}] =
      discover(key, op, [op])

    IO.puts("preflight signed discovery #{op} requires approval")

    {403, %{"stage" => "denied", "error" => %{"code" => "approval_required"}}} =
      submit(key, op, version, input, op)

    IO.puts("preflight signed write #{op} denied without approval")
  end

  # The fixture operator approves only the independently constructed inputs.
  # The signer receives a dispatch ID, never a decision or approval handle.
  def approved(key, caller, owner, op, version, input) do
    dispatch = UUIDv7.generate()
    {:ok, %{result: plan}} = Dispatcher.dry_run(caller, op, version, input)
    {:ok, :approve} = Approvals.decide(owner, plan, :approve)
    grants = Application.fetch_env!(:exos, Executions)
    binding = {caller.gateway, caller.principal, caller.target}
    policy = put_in(grants, [binding, :approved], %{dispatch => plan.approval_id})
    Application.put_env(:exos, Executions, policy)

    try do
      {202, %{"stage" => "succeeded", "execution_id" => id, "result" => result}} =
        submit(key, op, version, input, op, dispatch)

      {:ok, ^id} = UUIDv7.cast(id)

      {202, %{"stage" => "succeeded", "execution_id" => ^id} = retry} =
        submit(key, op, version, input, op, dispatch)

      false = Map.has_key?(retry, "result")
      IO.puts("preflight signed write #{op} succeeded, retry recovered receipt only")
      result
    after
      Application.put_env(:exos, Executions, grants)
    end
  end

  defp submit(key, op, version, input, permission, dispatch \\ UUIDv7.generate()) do
    scopes = [permission, "executions.read", "executions.submit"]

    scopes =
      if op in ~w(package.install git.clone process.echo),
        do: ["executions.mutate" | scopes],
        else: scopes

    scopes = Enum.sort(scopes)
    step = %{step_id: "one", operation_id: op, contract_version: version, input: input}

    # A retry must repeat the signed bytes, so it needs the original nonce.
    nonce = Process.get({:nonce, dispatch}) || nonce()
    Process.put({:nonce, dispatch}, nonce)
    post(key, "/executions", scopes, %{dispatch_id: dispatch, nonce: nonce, steps: [step]})
  end

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp post(key, path, scopes, payload, extra \\ %{}) do
    if Exchange.enabled?() and extra == %{} do
      Exchange.relay(path, payload, &deliver/3)
    else
      local_post(key, path, scopes, payload, extra)
    end
  end

  defp local_post(key, path, scopes, payload, extra) do
    bytes = Jason.encode!(payload)
    now = System.os_time(:millisecond)

    claims = %{
      "id" => UUIDv7.generate(),
      "gateway" => "local",
      "key_id" => "test",
      "principal" => "agent",
      "target" => "vm",
      "audience" => "vm",
      "method" => "POST",
      "host" => @host,
      "path" => path,
      "issued_at" => now,
      "deadline" => now + 30_000,
      "scopes" => scopes,
      "api_version" => "1",
      "headers_sha256" => Assertion.Headers.sha256(@headers),
      "body" => %{"length" => byte_size(bytes), "sha256" => digest(bytes)}
    }

    deliver(path, Assertion.sign(Map.merge(claims, extra), key), bytes)
  end

  defp deliver(path, assertion, bytes) do
    headers = [{"exos-assertion", assertion} | @headers]

    forwarded = [
      {"x-forwarded-method", "POST"},
      {"x-forwarded-host", @host},
      {"x-forwarded-uri", path}
    ]

    {204, admission, ""} = request("GET /admission", headers ++ forwarded, "")
    sequence = Map.fetch!(admission, "exos-journal-sequence")

    {status, _, body} =
      request("POST " <> path, [{"exos-journal-sequence", sequence} | headers], bytes)

    {status, Jason.decode!(body)}
  end

  defp request(line, headers, body) do
    socket = System.fetch_env!("EXOS_HTTP_SOCKET")
    {:ok, conn} = :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], 5000)

    try do
      :ok =
        :gen_tcp.send(conn, [
          line,
          " HTTP/1.1\r\nhost: ",
          @host,
          "\r\nconnection: close\r\n",
          Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end),
          "content-length: ",
          Integer.to_string(byte_size(body)),
          "\r\n\r\n",
          body
        ])

      [head, data] = :binary.split(receive_all(conn, ""), "\r\n\r\n")
      ["HTTP/1.1 " <> status | fields] = String.split(head, "\r\n")
      {code, _} = Integer.parse(status)

      response =
        Map.new(fields, fn field ->
          [name, value] = String.split(field, ": ", parts: 2)
          {String.downcase(name), value}
        end)

      {code, response, data}
    after
      :gen_tcp.close(conn)
    end
  end

  defp receive_all(conn, acc) when byte_size(acc) <= 131_072 do
    case :gen_tcp.recv(conn, 0, 10000) do
      {:ok, data} -> receive_all(conn, acc <> data)
      {:error, :closed} -> acc
    end
  end

  def echo(key, caller, owner, phase) do
    path = System.fetch_env!("EXOS_TEST_ECHO")
    sha = digest(File.read!(path))
    resources = %{"workspace" => "project", "sha256" => sha}

    input =
      Map.merge(resources, %{"directory" => "demo", "first" => "two words", "second" => "*.txt"})

    op = "process.echo"
    :ok = Registry.register(ExOS.Process.Echo)
    Application.put_env(:exos, ExOS.Process.Echo, %{path: path, sha256: sha})
    requester = %{caller | scopes: [op]}

    for {policy, actor} <- [{Dispatcher, requester}, {Approvals, owner}] do
      grant = %{resources: resources, permissions: actor.scopes}
      binding = {actor.gateway, actor.principal, actor.target, op, "2"}

      Application.put_env(
        :exos,
        policy,
        Map.put(Application.fetch_env!(:exos, policy), binding, [grant])
      )
    end

    allow([{op, "2", input}])
    refused(key, op, input)

    if phase == "install" do
      result = approved(key, requester, owner, op, "2", input)

      %{
        "reason" => "exited",
        "exit_status" => 0,
        "stdout_truncated" => false,
        "stderr_base64" => ""
      } = result

      "two words *.txt\n" = Base.decode64!(result["stdout_base64"])
      IO.puts("preflight signed process.echo verified literal operands")
    end
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
