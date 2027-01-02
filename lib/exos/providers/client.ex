defmodule ExOS.Providers.Client do
  @moduledoc """
  Sends one request of the provider protocol, `exos-provider/1`, over a provider's
  private Unix socket.

  Every request has a time limit and its answer a size limit. **Nothing is ever sent
  twice**, because a provider may have accepted what it did not answer. That is also why
  this is not `:httpc`, which can send a request again when a connection closes, and
  reads error answers of any size. OTP parses the head of the answer.
  """
  alias ExOS.Providers.{Binding, Contract}
  alias ExOS.UUIDv7

  @protocol "exos-provider/1"

  # The furthest deadline that a provider accepts.
  @longest_ms :timer.minutes(5)

  # Room for the most operations that a cassette can have.
  @max_manifest 1_048_576

  # A receipt holds a result of up to 512 KiB, and a plan comes with its effects and preview.
  @max_receipt 1_048_576
  @max_plan 1_048_576
  @max_usage 262_144

  # The provider can still answer after the deadline, when it recorded how the work ended.
  @grace_ms 3_000

  # Every answer but the one that was asked for is a short error.
  @max_error 65_536
  @max_line 8_192
  # RFC 6455, section 1.3.
  @websocket "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  @max_headers 64

  @typedoc """
    * `:not_sent` - no connection, so the provider has seen nothing.
    * `:no_answer` - the connection closed or the time ended. The provider may have
      accepted the request.
    * `:invalid_answer` - what came back is not an answer of the protocol, or is too
      large. The provider may have accepted the request.
    * `:failed` - the result of a read does not fit its contract.
    * `{:refused, error}` - the provider's typed error, with its `"kind"`.
  """
  @type failure :: :not_sent | :no_answer | :invalid_answer | :failed | {:refused, map()}

  @doc "The protocol version that core speaks."
  @spec protocol() :: String.t()
  def protocol, do: @protocol

  @doc "The provider's live manifest: its packaged one, with its binding and its guard."
  @spec manifest(Path.t(), pos_integer()) :: {:ok, map()} | {:error, failure()}
  def manifest(socket, timeout),
    do: request(socket, "GET", "/provider/manifest", "", {@max_manifest, timeout})

  @doc """
  Runs a read-only operation of a verified binding.

  A read changes nothing, so the caller may send it again within its own deadline. This
  function never does. An answer larger than the contract declares is not read. The
  caller checks the input with `Contract.check_input/2` before it records anything.
  """
  @spec read(Binding.t(), Contract.t(), map(), pos_integer()) ::
          {:ok, term()} | {:error, failure()}
  def read(%Binding{} = binding, %Contract{effects: :read_only} = contract, input, timeout) do
    body = binding |> named(contract) |> Map.put("input", input) |> Jason.encode!()

    # The contract counts the result alone, without the object around it.
    max = contract.max_result_bytes + byte_size(~s({"result":}))

    case request(binding.socket, "POST", "/provider/reads", body, {max, timeout}) do
      {:ok, %{"result" => result} = answer} when map_size(answer) == 1 ->
        with :ok <- Contract.check_result(contract, result), do: {:ok, result}

      {:ok, _} ->
        {:error, :invalid_answer}

      error ->
        error
    end
  end

  @doc """
  Asks for the exact plan of an operation that changes something. The provider changes
  nothing here. The caller checks the input first.
  """
  @spec plan(Binding.t(), Contract.t(), map(), pos_integer()) ::
          {:ok, map()} | {:error, failure()}
  def plan(%Binding{} = binding, %Contract{effects: :planned} = contract, input, timeout) do
    body = binding |> named(contract) |> Map.put("input", input) |> Jason.encode!()
    request(binding.socket, "POST", "/provider/plans", body, {@max_plan, timeout})
  end

  @doc """
  Asks what the namespaces of the target use, for an operation that changes something. The
  answer is as the provider sent it, and `ExOS.Providers.Usage` checks it.
  """
  @spec usage(Binding.t(), Contract.t(), pos_integer()) :: {:ok, map()} | {:error, failure()}
  def usage(%Binding{} = binding, %Contract{effects: :planned} = contract, timeout) do
    body = binding |> named(contract) |> Jason.encode!()
    request(binding.socket, "POST", "/provider/usage", body, {@max_usage, timeout})
  end

  @doc """
  Submits an admitted plan. `submission` has the other fields of the request, and `digest`
  is the one that was admitted. The provider starts nothing after `deadline`, in Unix
  milliseconds. This waits a little longer for its answer.

  Only `:not_sent` and a refusal other than `outcome_unknown` or `receipt_conflict` say that
  nothing was submitted. After any other failure, read the receipt.
  """
  @spec submit(Binding.t(), Contract.t(), map(), String.t(), integer()) ::
          {:ok, map()} | {:error, failure()}
  def submit(
        %Binding{} = binding,
        %Contract{effects: :planned} = contract,
        submission,
        digest,
        deadline
      ) do
    body = binding |> named(contract) |> Map.merge(submission) |> Jason.encode!()
    fields = ["exos-plan-digest: ", digest, "\r\n"]
    until = {@max_receipt, {:until, deadline}}
    binding.socket |> request("POST", "/provider/submissions", body, until, fields) |> receipt()
  end

  @doc """
  Reads a receipt. That changes nothing, so it can be repeated. For work that still runs the
  provider asks its backend, for up to `timeout`.
  """
  @spec receipt(Binding.t(), String.t(), pos_integer()) :: {:ok, map()} | {:error, failure()}
  def receipt(%Binding{socket: socket}, "sha256:" <> _ = id, timeout) do
    until = {@max_receipt, {:until, System.system_time(:millisecond) + timeout}}
    socket |> request("GET", "/provider/receipts/" <> id, "", until) |> receipt()
  end

  defp receipt({:ok, %{"receipt" => %{} = receipt}}), do: {:ok, receipt}
  defp receipt({:ok, _}), do: {:error, :invalid_answer}
  defp receipt(error), do: error

  # The binding and the operation, which every request about work names.
  defp named(binding, contract) do
    %{
      "provider" => binding.provider,
      "target" => binding.target,
      "generation" => binding.generation,
      "operation_id" => contract.operation_id,
      "contract_version" => contract.contract_version
    }
  end

  @doc """
  Opens the WebSocket on which the provider reports. The caller owns the socket, which is
  passive and carries `ExOS.Providers.WebSocket` frames. `timeout` covers the handshake.
  """
  @spec observe(Path.t(), pos_integer()) :: {:ok, :gen_tcp.socket()} | {:error, failure()}
  def observe(path, timeout) do
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    accept = Base.encode64(:crypto.hash(:sha, key <> @websocket))

    upgrade = [
      "connection: Upgrade\r\nupgrade: websocket\r\n",
      "sec-websocket-version: 13\r\nsec-websocket-key: #{key}\r\n"
    ]

    with {:ok, socket, deadline, until} <- connect(path, timeout) do
      _ = :gen_tcp.send(socket, head("GET", "/provider/observe", deadline, upgrade))

      with {:ok, {:http_response, _, 101, _}} <- receive_packet(socket, until),
           {:ok, %{"exos-protocol" => @protocol, "sec-websocket-accept" => ^accept}} <-
             headers(socket, until, %{}, 0),
           :ok <- :inet.setopts(socket, packet: :raw) do
        {:ok, socket}
      else
        error ->
          :gen_tcp.close(socket)
          failure(error)
      end
    end
  end

  defp request(path, method, route, body, {max_bytes, time}, extra \\ []) do
    with {:ok, socket, deadline, until} <- connect(path, time) do
      fields = [
        extra,
        "connection: close\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(body)}\r\n"
      ]

      try do
        exchange(socket, [head(method, route, deadline, fields), body], max_bytes, until, route)
      after
        :gen_tcp.close(socket)
      end
    end
  end

  defp connect(path, {:until, deadline}) do
    case deadline - System.system_time(:millisecond) do
      left when left in 1..@longest_ms -> connect(path, left + @grace_ms, deadline)
      _ -> {:error, :not_sent}
    end
  end

  defp connect(path, timeout) when timeout in 1..@longest_ms,
    do: connect(path, timeout, System.system_time(:millisecond) + timeout)

  # The provider gets a time of day. Core's own clock for it cannot jump.
  defp connect(path, timeout, deadline) do
    until = System.monotonic_time(:millisecond) + timeout

    options = [
      :binary,
      active: false,
      packet: :http_bin,
      packet_size: @max_line,
      send_timeout: timeout,
      send_timeout_close: true
    ]

    case :gen_tcp.connect({:local, path}, 0, options, timeout) do
      {:ok, socket} -> {:ok, socket, deadline, until}
      {:error, _} -> {:error, :not_sent}
    end
  end

  # A provider can refuse a caller before it reads the request, so a failed send may
  # still have an answer.
  defp exchange(socket, request, max_bytes, until, route) do
    _ = :gen_tcp.send(socket, request)

    with {:ok, {:http_response, _, status, _}} <- receive_packet(socket, until),
         {:ok, headers} <- headers(socket, until, %{}, 0),
         limit = if(status == 200, do: max_bytes, else: @max_error),
         {:ok, length} <- length(headers, limit),
         {:ok, bytes} <- body(socket, length, until) do
      answer(status, decode(route, bytes))
    else
      error -> failure(error)
    end
  end

  # Never let a second occurrence of a namespace or counter replace the first.
  defp decode("/provider/usage", bytes) do
    case JSON.decode(bytes, nil, object_finish: &unique/2) do
      {report, _, ""} -> {:ok, report}
      _ -> :error
    end
  catch
    :duplicate -> :error
  end

  defp decode(_, bytes), do: Jason.decode(bytes)

  defp unique(entries, acc) do
    fields = Map.new(entries)
    if map_size(fields) != length(entries), do: throw(:duplicate)
    {fields, acc}
  end

  defp failure({:error, reason}) when reason in [:closed, :timeout], do: {:error, :no_answer}
  defp failure(_), do: {:error, :invalid_answer}

  defp head(method, route, deadline, fields) do
    [
      "#{method} #{route} HTTP/1.1\r\nhost: localhost\r\n",
      "exos-protocol: #{@protocol}\r\nexos-request-id: #{UUIDv7.generate()}\r\n",
      "exos-deadline: #{deadline}\r\n",
      fields,
      "\r\n"
    ]
  end

  defp headers(_, _, _, @max_headers), do: :too_many

  defp headers(socket, until, headers, count) do
    case receive_packet(socket, until) do
      {:ok, {:http_header, _, _, name, value}} ->
        name = String.downcase(name)

        # Of two lengths, neither can be trusted.
        if is_map_key(headers, name),
          do: :repeated,
          else: headers(socket, until, Map.put(headers, name, value), count + 1)

      {:ok, :http_eoh} ->
        {:ok, headers}

      other ->
        other
    end
  end

  defp length(%{"exos-protocol" => @protocol, "content-length" => length} = headers, limit)
       when not is_map_key(headers, "transfer-encoding") do
    case Integer.parse(length) do
      {length, ""} when length in 1..limit//1 -> {:ok, length}
      _ -> :invalid
    end
  end

  defp length(_, _), do: :invalid

  defp body(socket, length, until) do
    with :ok <- :inet.setopts(socket, packet: :raw),
         do: :gen_tcp.recv(socket, length, left(until))
  end

  defp receive_packet(socket, until), do: :gen_tcp.recv(socket, 0, left(until))
  defp left(until), do: max(until - System.monotonic_time(:millisecond), 0)

  defp answer(200, {:ok, %{} = body}), do: {:ok, body}

  defp answer(status, {:ok, %{"error" => %{"kind" => kind} = error}})
       when status != 200 and is_binary(kind),
       do: {:error, {:refused, error}}

  defp answer(_, _), do: {:error, :invalid_answer}
end
