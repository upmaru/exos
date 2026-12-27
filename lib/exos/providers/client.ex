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

  # Every answer but the one that was asked for is a short error.
  @max_error 65_536
  @max_line 8_192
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
    body =
      Jason.encode!(%{
        "provider" => binding.provider,
        "target" => binding.target,
        "generation" => binding.generation,
        "operation_id" => contract.operation_id,
        "contract_version" => contract.contract_version,
        "input" => input
      })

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

  defp request(path, method, route, body, {max_bytes, timeout}) when timeout in 1..@longest_ms do
    # The provider gets a time of day. Core's own clock for it cannot jump.
    deadline = System.system_time(:millisecond) + timeout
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
      {:ok, socket} ->
        try do
          exchange(
            socket,
            [head(method, route, deadline, byte_size(body)), body],
            max_bytes,
            until
          )
        after
          :gen_tcp.close(socket)
        end

      {:error, _} ->
        {:error, :not_sent}
    end
  end

  # A provider can refuse a caller before it reads the request, so a failed send may
  # still have an answer.
  defp exchange(socket, request, max_bytes, until) do
    _ = :gen_tcp.send(socket, request)

    with {:ok, {:http_response, _, status, _}} <- receive_packet(socket, until),
         {:ok, headers} <- headers(socket, until, %{}, 0),
         limit = if(status == 200, do: max_bytes, else: @max_error),
         {:ok, length} <- length(headers, limit),
         {:ok, bytes} <- body(socket, length, until) do
      answer(status, Jason.decode(bytes))
    else
      {:error, reason} when reason in [:closed, :timeout] -> {:error, :no_answer}
      _ -> {:error, :invalid_answer}
    end
  end

  defp head(method, route, deadline, length) do
    [
      "#{method} #{route} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n",
      "exos-protocol: #{@protocol}\r\nexos-request-id: #{UUIDv7.generate()}\r\n",
      "exos-deadline: #{deadline}\r\ncontent-type: application/json\r\n",
      "content-length: #{length}\r\n\r\n"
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
