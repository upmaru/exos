defmodule ExOS.ProviderKit.Observer do
  @moduledoc """
  The WebSocket at `/provider/observe`.

  It sends every receipt that changes, as a hint: a receipt sent while nobody is
  connected is not sent again, and `GET /provider/receipts/{id}` has the truth. ExOS ends
  the connection at a message over 256 KiB, so of a larger receipt only the ID and the
  stage are sent.

  Outcomes and starts are sent in batches from the oldest, and stay on disk until ExOS answers
  `{"type":"acknowledge","id":...}` with the last ID it has journalled. The next batch
  follows then. An outcome can arrive twice, after a reconnect.

  ExOS sends `{"type":"reader_key","reader":...}` first and after each change, with the host
  ID, the key ID and the public key that bodies are sealed to, or with `null` if there is no
  key. The provider keeps the last one also while ExOS is away.
  """
  @behaviour :cowboy_websocket
  alias ExOS.ProviderKit
  alias ExOS.ProviderKit.{Envelope, Error, Outcomes, Seal}

  @ping_ms 20_000
  # The most that ExOS takes in one message.
  @max_message 262_144

  @doc false
  def publish(registry, message) do
    Registry.dispatch(registry, :observers, fn observers ->
      for {pid, _} <- observers, do: send(pid, message)
    end)
  end

  @impl true
  def init(req, config) do
    req = :cowboy_req.set_resp_header("exos-protocol", ProviderKit.protocol(), req)

    case Envelope.read(&List.wrap(:cowboy_req.header(&1, req, []))) do
      {:ok, envelope} ->
        req = :cowboy_req.set_resp_header("exos-request-id", envelope.request_id, req)
        options = %{max_frame_size: 4_096, idle_timeout: 3 * @ping_ms}
        {:cowboy_websocket, req, %{config: config, waiting_for: nil}, options}

      {:error, kind} ->
        refuse(req, config, Error.render(kind))

      {:error, kind, details} ->
        refuse(req, config, Error.render(kind, details))
    end
  end

  defp refuse(req, config, {status, body}) do
    headers = %{"content-type" => "application/json"}
    {:ok, :cowboy_req.reply(status, headers, Jason.encode!(body), req), config}
  end

  @impl true
  def websocket_init(state) do
    {:ok, _} = Registry.register(state.config.observers, :observers, nil)
    Process.send_after(self(), :ping, @ping_ms)
    batch(state)
  end

  @impl true
  def websocket_handle({:text, text}, state) do
    case Jason.decode(text) do
      {:ok, %{"type" => "acknowledge", "id" => id} = frame}
      when map_size(frame) == 2 and is_integer(id) ->
        Outcomes.acknowledge(state.config.outcomes, id)
        if state.waiting_for && id >= state.waiting_for, do: batch(state), else: {[], state}

      {:ok, %{"type" => "reader_key", "reader" => reader} = frame} when map_size(frame) == 2 ->
        reader(reader, state)

      _ ->
        {[{:close, 1008, "unknown frame"}], state}
    end
  end

  def websocket_handle(_, state), do: {[], state}

  defp reader(nil, state) do
    :ok = Outcomes.put_reader(state.config.outcomes, nil)
    {[], state}
  end

  defp reader(reader, state) do
    case Seal.reader(reader) do
      {:ok, reader} ->
        :ok = Outcomes.put_reader(state.config.outcomes, reader)
        {[], state}

      :error ->
        {[{:close, 1008, "invalid reader key"}], state}
    end
  end

  @impl true
  def websocket_info({:receipt, receipt}, state) do
    {:text, text} = whole = receipt_frame(receipt)

    if byte_size(text) <= @max_message,
      do: {[whole], state},
      else: {[receipt_frame(Map.take(receipt, ["id", "stage"]))], state}
  end

  def websocket_info(:outcomes, %{waiting_for: nil} = state), do: batch(state)

  def websocket_info(:ping, state) do
    Process.send_after(self(), :ping, @ping_ms)
    {[:ping], state}
  end

  def websocket_info(_, state), do: {[], state}

  defp batch(state) do
    pending = Outcomes.pending(state.config.outcomes)
    last = List.last(pending)
    {Enum.map(pending, &frame/1), %{state | waiting_for: last && last["id"]}}
  end

  defp receipt_frame(receipt), do: frame(%{"type" => "receipt", "receipt" => receipt})
  defp frame(body), do: {:text, Jason.encode!(body)}
end
