defmodule ExOS.Providers.Observation do
  @moduledoc """
  One connection to a provider's `/provider/observe`, from its start to its end.

  The provider sends what it has to report, oldest first, and keeps each record until core
  acknowledges it. Core journals one record at a time and acknowledges it only after the
  commit. If the journal cannot append, the connection ends without an acknowledgement, and
  the provider sends the record again on the next one.

  A record that breaks the protocol would be sent forever and hold back all later ones, so
  a gap in the journal stands for it (`ExOS.Journal.Routed.refuse/2`).
  """
  require Logger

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
      provider = %{id: id, label: label}
      loop(socket, provider, Keyword.fetch!(opts, :silence), "")
    end
    |> elem(1)
  end

  defp loop(socket, provider, silence, buffer) do
    with {:ok, frame, rest} <- next(socket, silence, buffer),
         :ok <- handle(frame, socket, provider),
         do: loop(socket, provider, silence, rest)
  end

  defp next(socket, silence, buffer) do
    with :more <- WebSocket.decode(buffer, @max_message),
         {:ok, bytes} <- :gen_tcp.recv(socket, 0, silence) do
      next(socket, silence, buffer <> bytes)
    else
      {:ok, _, _} = frame -> frame
      :invalid -> {:error, :invalid_message}
      {:error, :timeout} -> {:error, :silent}
      {:error, _} -> {:error, :closed}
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
