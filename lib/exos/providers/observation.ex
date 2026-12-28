defmodule ExOS.Providers.Observation do
  @moduledoc """
  One connection to a provider's `/provider/observe`, from its start to its end.

  The provider sends what it has to report, oldest first, and keeps each record until core
  acknowledges it. Core journals one record at a time and acknowledges it only after the
  commit. If the journal cannot append, the connection ends without an acknowledgement, and
  the provider sends the record again on the next one.

  A record that breaks the protocol would be sent forever and hold back all later ones, so
  a gap in the journal stands for it (`ExOS.Journal.Routed.refuse/2`).

  Core sends the reader key before it reads anything, and again after each change, because
  the provider seals the bodies of routed requests to it. Without a key it says so.
  """
  require Logger

  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal.Routed
  alias ExOS.Providers.{Client, EnabledSet, WebSocket}

  # Two bodies of 64 KiB, sealed and in base64url, and the rest of a record.
  @max_message 262_144
  # The largest whole number that every JSON reader takes. An acknowledgement repeats the ID.
  @max_id 9_007_199_254_740_991

  @type reason :: Client.failure() | :closed | :silent | :invalid_message | :journal_unavailable

  @doc """
  Observes the provider until the connection ends, and returns why. `:timeout` is for the
  handshake. A provider that sends nothing for `:silence` is given up, because it pings
  more often than that. Both are in milliseconds.
  """
  @spec run(EnabledSet.entry(), keyword()) :: reason()
  def run(%{provider: id, label: label, socket: path}, opts) when is_binary(label) do
    with {:ok, socket} <- Client.observe(path, Keyword.fetch!(opts, :timeout)) do
      :ok = Keys.subscribe()
      silence = Keyword.fetch!(opts, :silence)
      provider = %{id: id, label: label}
      # It has sent nothing yet, not even that there is no key.
      loop(%{socket: socket, provider: provider, silence: silence, reader: :unknown}, "")
    end
    |> elem(1)
  end

  defp loop(state, buffer) do
    with {:ok, state} <- send_reader(state),
         {:ok, frame, rest, state} <- next(state, buffer),
         :ok <- handle(frame, state.socket, state.provider),
         do: loop(state, rest)
  end

  # `:seed_changed` wakes the connection up, and every frame, such as a ping, looks again.
  # The state that comes back knows which key was sent last.
  defp next(%{socket: socket} = state, buffer) do
    with :more <- WebSocket.decode(buffer, @max_message),
         {:ok, bytes} <- receive_bytes(socket, state.silence) do
      next(state, buffer <> bytes)
    else
      {:ok, frame, rest} -> {:ok, frame, rest, state}
      :seed_changed -> with {:ok, state} <- send_reader(state), do: next(state, buffer)
      :invalid -> {:error, :invalid_message}
      {:error, _} = error -> error
    end
  end

  defp receive_bytes(socket, silence) do
    # A closed socket says so in a message, unless it was closed before this.
    case :inet.setopts(socket, active: :once) do
      :ok ->
        receive do
          {:tcp, ^socket, bytes} -> {:ok, bytes}
          {:tcp_closed, ^socket} -> {:error, :closed}
          {:tcp_error, ^socket, _} -> {:error, :closed}
          :seed_changed -> :seed_changed
        after
          silence -> {:error, :silent}
        end

      {:error, _} ->
        {:error, :closed}
    end
  end

  # Without a usable seed there is no key that a body could be sealed to.
  defp send_reader(%{reader: sent} = state) do
    reader =
      case Keys.current() do
        {:ok, %Seed{reader: %{} = reader, host_id: host}} ->
          key = Base.url_encode64(reader.public_key, padding: false)
          %{host_id: host, key_id: reader.key_id, public_key: key}

        _ ->
          nil
      end

    if reader == sent do
      {:ok, state}
    else
      message = Jason.encode!(%{type: "reader_key", reader: reader})

      with :ok <- send_frame(state.socket, :text, message),
           do: {:ok, %{state | reader: reader}}
    end
  end

  defp handle({:text, text}, socket, provider) do
    case Jason.decode(text) do
      # A hint. Whoever waits for a receipt asks for it.
      {:ok, %{"type" => "receipt"}} ->
        :ok

      {:ok, %{"type" => _, "id" => id} = record} when id in 0..@max_id ->
        with {:ok, _} <- journal(provider, record),
             do: send_frame(socket, :text, Jason.encode!(%{type: "acknowledge", id: id}))

      _ ->
        {:error, :invalid_message}
    end
  end

  defp handle({:ping, payload}, socket, _), do: send_frame(socket, :pong, payload)
  defp handle(:pong, _, _), do: :ok
  defp handle(:close, _, _), do: {:error, :closed}

  defp journal(provider, record) do
    with {:error, :invalid_record} <- Routed.record(provider, record) do
      # What it contains may be a secret.
      Logger.error("Provider #{provider.id} reported a record that breaks the protocol.")
      Routed.refuse(provider, record)
    end
  end

  defp send_frame(socket, kind, payload) do
    with {:error, _} <- :gen_tcp.send(socket, WebSocket.encode(kind, payload)),
         do: {:error, :closed}
  end
end
