# Only the VM test driver and the operator can access this exchange. The
# gateway signs the complete request outside the VM. This relay checks the
# workflow against the operator's expectations, then delivers the original
# bytes to the release. Neither approvals nor private keys cross the exchange.
defmodule Exchange do
  def keys(entry) do
    if directory() do
      %{"public_key" => public} = receive_file("public")
      [entry, %{"key_id" => "external", "public_key" => public}]
    else
      [entry]
    end
  end

  def publish_pin(operation, input) do
    if directory() do
      send_file(operation, Map.take(input, ["sha256", "source"]))
    end
  end

  def enabled?, do: directory() != nil

  def relay(path, expected, deliver) do
    send_file("ticket", %{dispatch_id: expected[:dispatch_id]})
    %{"assertion" => signature, "body" => bytes, "path" => route} = receive_file("request")
    true = route == path and Jason.decode!(bytes) == Jason.decode!(Jason.encode!(expected))
    true = byte_size(signature) <= 16_384 and not String.contains?(signature, ["\r", "\n"])
    {status, body} = deliver.(path, signature, bytes)
    send_file("response", %{status: status, body: body})
    {status, body}
  end

  defp directory, do: System.get_env("EXOS_TEST_CHANNEL")

  defp send_file(name, value) do
    path = Path.join(directory(), name)
    File.write!(path <> ".tmp", Jason.encode!(value), [:exclusive])
    File.rename!(path <> ".tmp", path)
  end

  defp receive_file(name), do: poll(Path.join(directory(), name), 1_500)

  defp poll(_, 0), do: raise("standalone gateway timed out")

  defp poll(path, remaining) do
    case File.read(path) do
      {:ok, bytes} when byte_size(bytes) <= 131_072 ->
        File.rm!(path)
        Jason.decode!(bytes)

      {:error, :enoent} ->
        Process.sleep(40)
        poll(path, remaining - 1)

      _ ->
        raise "invalid gateway exchange"
    end
  end
end

# Test-only client of the packaged Unix socket. No MCP or enrolled authority.
defmodule Preflight do
  alias ExOS.{Assertion, Dispatcher, Executions, UUIDv7}
  alias ExOS.Capability.{Approvals, Registry}
  alias ExOS.Gateway.{Keys, Seed}

  @host "fixture.internal"
  @headers [{"content-type", "application/json"}]

  def start do
    {:ok, key, _} = Teals.MLDSA65.generate_key()
    {:ok, public} = Teals.MLDSA65.public_key(key)
    entry = %{"key_id" => "test", "public_key" => Base.url_encode64(public, padding: false)}

    {:ok, seed} =
      Seed.parse(%{
        "version" => 1,
        "host_id" => "vm",
        "domain" => @host,
        "gateways" => [%{"id" => "local", "keys" => Exchange.keys(entry)}]
      })

    :ok = Keys.put(seed)
    key
  end

  # Remove this negative control when the host verifies enrolled policy.
  def check_enrollment(key) do
    {400, %{"error" => %{"code" => "unsupported_execution_api"}}} =
      post(key, "/catalog/search", ["package.search"], %{query: "package.search"}, %{
        "generation" => 1
      })

    IO.puts("preflight enrollment generation refused")
  end

  def discover(key, op, scopes) do
    {200, %{"results" => results}} = post(key, "/catalog/search", scopes, %{query: op})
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
    if op in ["git.clone", "process.echo"], do: Exchange.publish_pin(op, input)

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
    post(key, "/executions", scopes, %{dispatch_id: dispatch, steps: [step]})
  end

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

  def echo(key, caller, owner) do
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

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
