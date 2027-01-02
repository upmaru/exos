defmodule ExOS.Kit.Fixture do
  @moduledoc """
  A provider listener on a temporary Unix socket, scripted Unix-socket backends and
  a raw client. Nothing here reaches a real Incus or Docker.
  """
  alias ExOS.Kit.{Bundle, Listener, Outcomes, PeerCheck, Server, TestHandler}

  @socket [:binary, active: false, exit_on_close: false, send_timeout: 5_000]

  @doc "A short directory: a Unix socket path is limited to about 100 bytes."
  def directory do
    path = Path.join("/tmp", "exp-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower))
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  @doc "Starts a provider listener and returns its socket path."
  def listener(opts) do
    socket = Path.join(directory(), "http.sock")
    defaults = [socket: socket, name: make_ref(), peers: [uid()], provider: []]
    ExUnit.Callbacks.start_supervised!({Listener, Keyword.merge(defaults, opts)}, id: make_ref())
    socket
  end

  @doc """
  Starts a whole provider with `ExOS.Kit.TestHandler`. `callbacks` replace the
  handler's answers. Returns its socket, name and state directory.
  """
  def provider(callbacks \\ [], opts \\ []) do
    directory = Keyword.get_lazy(opts, :state_directory, &directory/0)
    socket = Path.join(directory, "http.sock")
    name = Module.concat(ExOS.Kit.Test, "P#{System.unique_integer([:positive])}")
    identity = [provider: "test-provider", version: "1.2.3"]
    {version, opts} = Keyword.pop(opts, :contract_version, "2")
    contracts = TestHandler.contracts(version)
    {:ok, _} = Bundle.build(contracts, directory, identity)

    defaults = [
      name: name,
      socket: socket,
      peers: [uid()],
      state_directory: directory,
      bundle: Bundle.load!(contracts, directory, identity),
      target: "host-1",
      generation: "7",
      handler: TestHandler,
      options: Map.new([observer: self()] ++ callbacks)
    ]

    ExUnit.Callbacks.start_supervised!({Server, Keyword.merge(defaults, opts)}, id: name)
    %{socket: socket, name: name, directory: directory}
  end

  @doc "A request for a plan, with any part replaced."
  def plan_body(overrides \\ %{}) do
    Map.merge(
      %{
        "provider" => "test-provider",
        "target" => "host-1",
        "generation" => "7",
        "operation_id" => "thing_create",
        "contract_version" => "2",
        "input" => %{"name" => "one"}
      },
      overrides
    )
  end

  @doc "A read, with any part of its body replaced."
  def read_thing(provider, overrides \\ %{}, headers \\ []) do
    body = %{"operation_id" => "thing_get"} |> Map.merge(overrides) |> plan_body()
    request(provider.socket, "POST", "/provider/reads", envelope(headers), body)
  end

  @doc "Asks for the usage, with any part of the body replaced."
  def usage(provider, overrides \\ %{}, headers \\ []) do
    body = plan_body() |> Map.delete("input") |> Map.merge(overrides)
    request(provider.socket, "POST", "/provider/usage", envelope(headers), body)
  end

  @doc "Plans over the socket. Returns the submission that core would make, and its digest."
  def admitted(provider, overrides \\ %{}) do
    {200, _, plan} = request(provider.socket, "POST", "/provider/plans", envelope(), plan_body())

    submission =
      plan_body()
      |> Map.delete("input")
      |> Map.merge(%{
        "execution_id" => "exec-1",
        "step_id" => "step-1",
        "guard" => plan["guard"],
        "plan" => plan["plan"],
        "policy" => "policy-1",
        "restricted" => []
      })
      |> Map.merge(overrides)

    {submission, plan["digest"]}
  end

  @doc "Submits, naming `digest` as the admitted one."
  def submit(provider, {submission, digest}, headers \\ []) do
    headers = envelope([{"exos-plan-digest", digest} | headers])
    request(provider.socket, "POST", "/provider/submissions", headers, submission)
  end

  def receipt(provider, id),
    do: request(provider.socket, "GET", "/provider/receipts/#{id}", envelope())

  @doc "The user that runs the tests, as the kernel reports it on a socket."
  def uid do
    path = Path.join(directory(), "uid.sock")
    listener = listen(path)
    client = connect(path)
    {:ok, server} = :gen_tcp.accept(listener, 1_000)
    {:ok, uid} = PeerCheck.uid(server)
    Enum.each([client, server, listener], &:gen_tcp.close/1)
    uid
  end

  @doc "Listens as a backend whose side the test plays."
  def listen(path) do
    {:ok, listener} = :gen_tcp.listen(0, [{:ip, {:local, path}} | @socket])
    listener
  end

  def accept(listener) do
    {:ok, socket} = :gen_tcp.accept(listener, 5_000)
    socket
  end

  def connect(path) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, @socket, 5_000)
    socket
  end

  @doc "Reads one HTTP head. Returns it with the bytes that came after it."
  def read_head(socket, buffer \\ "") do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      [_] ->
        {:ok, bytes} = :gen_tcp.recv(socket, 0, 5_000)
        read_head(socket, buffer <> bytes)
    end
  end

  @doc "Reads until `size` bytes are there, starting from `buffer`."
  def read(_socket, buffer, size) when byte_size(buffer) >= size, do: buffer

  def read(socket, buffer, size) do
    {:ok, bytes} = :gen_tcp.recv(socket, 0, 5_000)
    read(socket, buffer <> bytes, size)
  end

  @doc "Reads until the other side ends its stream."
  def read_to_end(socket, buffer \\ "") do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, bytes} -> read_to_end(socket, buffer <> bytes)
      {:error, :closed} -> buffer
    end
  end

  @doc "The envelope of a request that has five seconds."
  def envelope(overrides \\ []) do
    [
      {"exos-protocol", "exos-provider/1"},
      {"exos-request-id", "request-1"},
      {"exos-deadline", Integer.to_string(System.system_time(:millisecond) + 5_000)}
    ]
    |> Enum.reject(fn {name, _} -> List.keymember?(overrides, name, 0) end)
    |> Kernel.++(Enum.reject(overrides, fn {_, value} -> is_nil(value) end))
  end

  @doc "The header of a deadline in `ms` milliseconds."
  def soon(ms), do: [{"exos-deadline", "#{System.system_time(:millisecond) + ms}"}]

  @doc """
  Calls `request` with a deadline that passes while the provider's callback runs. Returns its
  answer, and what the callback told the test as `{tag, told}`.

  On a slow machine the deadline can pass before the callback has started. That request
  shows nothing about stopping it, so the next one gets more time.
  """
  def past_deadline(tag, request, times \\ [200, 1_000, 4_000])
  def past_deadline(tag, _, []), do: ExUnit.Assertions.flunk("no #{tag} within any deadline")

  def past_deadline(tag, request, [ms | longer]) do
    answer = request.(soon(ms))

    receive do
      {^tag, told} -> {answer, told}
    after
      0 -> past_deadline(tag, request, longer)
    end
  end

  @doc "One request on its own connection. Returns `{status, headers, decoded body}`."
  def request(path, method, target, headers \\ envelope(), body \\ nil) do
    body = if is_nil(body) or is_binary(body), do: body || "", else: Jason.encode!(body)
    socket = connect(path)

    :ok =
      :gen_tcp.send(socket, [
        head(method, target, [
          {"content-length", "#{byte_size(body)}"},
          {"connection", "close"} | headers
        ]),
        body
      ])

    {head, rest} = read_head(socket)
    body = read_to_end(socket, rest)
    :gen_tcp.close(socket)
    ["HTTP/1.1 " <> <<status::binary-size(3), _::binary>> | fields] = String.split(head, "\r\n")
    headers = Map.new(fields, &(String.split(&1, ": ", parts: 2) |> List.to_tuple()))
    {String.to_integer(status), headers, if(body == "", do: nil, else: Jason.decode!(body))}
  end

  @doc "One request's head, as bytes."
  def head(method, target, headers) do
    [
      "#{method} #{target} HTTP/1.1\r\nhost: provider\r\n",
      Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end),
      "\r\n"
    ]
  end

  @doc """
  Opens the observation WebSocket, whose answer must repeat the request ID. Returns
  the socket and the bytes after the 101.
  """
  def observe(path) do
    socket = connect(path)

    upgrade = [
      {"connection", "Upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-version", "13"},
      {"sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16))}
    ]

    :ok = :gen_tcp.send(socket, head("GET", "/provider/observe", envelope(upgrade)))
    {"HTTP/1.1 101" <> fields, rest} = read_head(socket)
    true = fields =~ "exos-request-id: request-1"
    {socket, rest}
  end

  @doc "Reads one text frame."
  def read_frame({socket, buffer}) do
    <<0x81, length, _::binary>> = buffer = read(socket, buffer, 2)
    # A longer length is in the next two or eight bytes.
    extra = %{126 => 2, 127 => 8}[length] || 0
    skip = 2 + extra
    buffer = read(socket, buffer, skip)
    size = if extra == 0, do: length, else: :binary.decode_unsigned(binary_part(buffer, 2, extra))

    <<_::binary-size(skip), text::binary-size(size), rest::binary>> =
      read(socket, buffer, skip + size)

    {Jason.decode!(text), {socket, rest}}
  end

  @doc "Waits until `done?` returns true."
  def eventually(done?, tries \\ 200) do
    unless done?.() do
      if tries == 0, do: ExUnit.Assertions.flunk("it did not happen")
      Process.sleep(10)
      eventually(done?, tries - 1)
    end
  end

  @doc """
  Sends the reader key as ExOS does, or that there is none. Waits until the provider has it.
  Returns the message's `reader`.
  """
  def put_reader(provider, observer, public) do
    reader =
      if public,
        do: %{
          "host_id" => "host-1",
          "key_id" => Base.encode16(:crypto.hash(:sha256, public), case: :lower),
          "public_key" => Base.url_encode64(public, padding: false)
        }

    :ok = send_frame(observer, %{"type" => "reader_key", "reader" => reader})
    outcomes = Server.outcomes(provider.name)
    eventually(fn -> (Outcomes.reader(outcomes) || %{})[:key_id] == reader["key_id"] end)
    reader
  end

  @doc "Reads the next record, which is not a receipt, and acknowledges it as ExOS does."
  def acknowledge_frame(observer) do
    {%{"id" => id} = record, observer} = read_frame(observer)
    :ok = send_frame(observer, %{"type" => "acknowledge", "id" => id})
    {record, observer}
  end

  @doc "Whether no frame arrives for a moment."
  def silent?({socket, ""}), do: :gen_tcp.recv(socket, 0, 150) == {:error, :timeout}

  def send_frame({socket, _}, body),
    do: :gen_tcp.send(socket, :cow_ws.masked_frame({:text, Jason.encode!(body)}, %{}))

  @doc "A whole message as a WebSocket client sends it. `first` is the first byte."
  def masked(first, payload) do
    mask = :crypto.strong_rand_bytes(4)
    pad = binary_part(:binary.copy(mask, div(byte_size(payload), 4) + 1), 0, byte_size(payload))
    [first, <<1::1, frame_size(payload)::bitstring>>, mask, :crypto.exor(payload, pad)]
  end

  @doc "The same from a server."
  def unmasked(first, payload), do: [first, <<0::1, frame_size(payload)::bitstring>>, payload]

  defp frame_size(payload) do
    case byte_size(payload) do
      size when size < 126 -> <<size::7>>
      size when size < 65_536 -> <<126::7, size::16>>
      size -> <<127::7, size::64>>
    end
  end

  @doc "Reads one message. Returns its first byte and its payload."
  def frame(socket) do
    <<fin::1, _::3, code::4, masked::1, size::7>> = exactly(socket, 2)

    size =
      case size do
        126 -> socket |> exactly(2) |> :binary.decode_unsigned()
        127 -> socket |> exactly(8) |> :binary.decode_unsigned()
        size -> size
      end

    mask = if masked == 1, do: exactly(socket, 4), else: <<0::32>>
    payload = if size > 0, do: exactly(socket, size), else: ""
    pad = binary_part(:binary.copy(mask, div(size, 4) + 1), 0, size)
    payload = :crypto.exor(payload, pad)
    if fin == 1, do: {0x80 + code, payload}, else: ExUnit.Assertions.flunk("a split message")
  end

  defp exactly(socket, size) do
    {:ok, bytes} = :gen_tcp.recv(socket, size, 5_000)
    bytes
  end
end
