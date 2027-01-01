defmodule ExOS.ProviderKit.PeerCheck do
  @moduledoc """
  Asks the kernel which user connected to the provider's socket, and refuses one
  that is not listed before reading any byte of its request.

  The socket's directory and mode already keep other users out. This check still
  holds when they are provisioned wrongly, and it records the refusal. A connection
  that the kernel itself refused never reaches the provider, so it is not recorded.

  This is a Ranch protocol in front of `:cowboy_clear`. The transport stays
  `:ranch_tcp`, which the raw handlers look for to keep half-close.
  """
  @behaviour :ranch_protocol

  require Logger
  alias ExOS.ProviderKit.Error

  # struct ucred from SO_PEERCRED, and struct xucred from LOCAL_PEERCRED.
  @linux {:raw, 1, 17, 12}
  @darwin {:raw, 0, 1, 76}

  @impl true
  def start_link(ref, transport, opts) do
    {:ok, :proc_lib.spawn_link(__MODULE__, :init, [self(), ref, transport, opts])}
  end

  @doc false
  def init(parent, ref, transport, %{peers: peers, cowboy: cowboy}) do
    receive do
      {:handshake, ^ref, ^transport, socket, _timeout} = handshake ->
        case uid(socket) do
          {:ok, uid} ->
            if uid in peers,
              do: serve(parent, ref, transport, cowboy, handshake),
              else: refuse(socket, uid)

          {:error, reason} ->
            refuse(socket, reason)
        end
    end
  end

  # `:ranch.recv_proxy_header/2` also reads this message early and puts it back.
  defp serve(parent, ref, transport, cowboy, handshake) do
    send(self(), handshake)
    :cowboy_clear.connection_process(parent, ref, transport, cowboy)
  end

  defp refuse(socket, peer) do
    Logger.warning("Refused a local peer on the provider socket: #{inspect(peer)}")
    :gen_tcp.send(socket, Error.raw_response(:peer_refused))
    # Closing with unread request bytes could drop the answer.
    :gen_tcp.shutdown(socket, :write)
    :gen_tcp.recv(socket, 0, 100)
    :gen_tcp.close(socket)
  end

  @doc "The user ID of the process at the other end of a Unix socket."
  @spec uid(:inet.socket()) :: {:ok, non_neg_integer()} | {:error, :no_peer_credentials}
  def uid(socket) do
    option = if :os.type() == {:unix, :linux}, do: @linux, else: @darwin

    case :inet.getopts(socket, [option]) do
      {:ok, [{:raw, 1, 17, <<_pid::native-32, uid::native-32, _gid::native-32>>}]} -> {:ok, uid}
      {:ok, [{:raw, 0, 1, <<0::native-32, uid::native-32, _::binary>>}]} -> {:ok, uid}
      _ -> {:error, :no_peer_credentials}
    end
  end
end
