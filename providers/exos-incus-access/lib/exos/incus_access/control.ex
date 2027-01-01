defmodule ExOS.IncusAccess.Control do
  @moduledoc """
  The private socket: `GET /status` and `PUT /list`, as in design decision 10, and nothing
  else.

  Only root can reach the directory of the socket. The kernel is asked as well who connects,
  before any byte of a request is read. That still holds if the directory is set up wrongly.
  """
  @behaviour :ranch_protocol

  require Logger

  alias ExOS.IncusAccess.Keeper

  @max_bytes 65_536
  @unchecked ~w(no_authority verification_unavailable)a

  # struct ucred from SO_PEERCRED, and struct xucred from LOCAL_PEERCRED.
  @linux {:raw, 1, 17, 12}
  @darwin {:raw, 0, 1, 76}

  @doc "`:socket` is the path, `:keeper` who answers, and `:peer` the one user that may ask."
  def child_spec(options),
    do: %{id: __MODULE__, start: {__MODULE__, :listen, [options]}, type: :supervisor}

  @doc false
  def listen(options) do
    socket = Keyword.fetch!(options, :socket)
    routes = [{:_, [{"/status", __MODULE__, options}, {"/list", __MODULE__, options}]}]

    cowboy = %{
      env: %{dispatch: :cowboy_router.compile(routes)},
      connection_type: :supervisor,
      protocols: [:http],
      max_keepalive: 1
    }

    transport = %{
      socket_opts: [ip: {:local, socket}, port: 0],
      connection_type: :supervisor,
      num_acceptors: 2,
      max_connections: 16
    }

    arguments = %{peer: Keyword.fetch!(options, :peer), cowboy: cowboy}

    with :ok <- remove_stale(socket),
         {:ok, pid} <-
           :ranch_embedded_sup.start_link(
             Keyword.get(options, :ref, __MODULE__),
             :ranch_tcp,
             transport,
             __MODULE__,
             arguments
           ) do
      File.chmod!(socket, 0o600)
      {:ok, pid}
    end
  end

  @doc "Whether a program answers on a socket."
  @spec served?(Path.t()) :: boolean()
  def served?(socket) do
    case :gen_tcp.connect({:local, socket}, 0, [], 500) do
      {:ok, connection} -> :gen_tcp.close(connection) == :ok
      _ -> false
    end
  end

  # What a run before this one left. Another program that runs keeps its socket.
  defp remove_stale(socket) do
    case File.lstat(socket) do
      {:error, :enoent} -> :ok
      {:ok, %{type: :other}} -> if served?(socket), do: {:error, :in_use}, else: File.rm(socket)
      _ -> {:error, :not_a_socket}
    end
  end

  @impl :ranch_protocol
  def start_link(ref, transport, arguments),
    do: {:ok, :proc_lib.spawn_link(__MODULE__, :accept, [self(), ref, transport, arguments])}

  @doc false
  def accept(parent, ref, transport, %{peer: peer, cowboy: cowboy}) do
    receive do
      {:handshake, ^ref, ^transport, socket, _} = handshake ->
        if uid(socket) == peer do
          send(self(), handshake)
          :cowboy_clear.connection_process(parent, ref, transport, cowboy)
        else
          Logger.warning("Refused a user on the control socket: #{inspect(uid(socket))}")
          :gen_tcp.close(socket)
        end
    end
  end

  # As in `ExOS.ProviderKit.PeerCheck`, which this program does not have.
  defp uid(socket) do
    option = if :os.type() == {:unix, :linux}, do: @linux, else: @darwin

    case :inet.getopts(socket, [option]) do
      {:ok, [{:raw, 1, 17, <<_pid::native-32, uid::native-32, _gid::native-32>>}]} -> uid
      {:ok, [{:raw, 0, 1, <<0::native-32, uid::native-32, _::binary>>}]} -> uid
      _ -> nil
    end
  end

  @doc false
  def init(request, options) do
    {status, body} = answer(request, options[:keeper])
    headers = %{"content-type" => "application/json", "connection" => "close"}

    {:ok, :cowboy_req.reply(status, headers, (body && Jason.encode!(body)) || "", request),
     options}
  end

  defp answer(%{method: "GET", path: "/status"}, keeper), do: {200, Keeper.status(keeper)}

  defp answer(%{method: "PUT", path: "/list"} = request, keeper) do
    with {:ok, list} <- body(request), {:ok, status} <- Keeper.put(keeper, list) do
      {200, status}
    else
      {:error, reason} -> {if(reason in @unchecked, do: 503, else: 422), %{error: reason}}
    end
  end

  defp answer(_, _), do: {405, nil}

  # Without a length nobody knows whether all of it has arrived.
  defp body(request) do
    with true <- is_integer(:cowboy_req.body_length(request)),
         {:ok, list, _} <- :cowboy_req.read_body(request, %{length: @max_bytes, period: 5_000}) do
      {:ok, list}
    else
      _ -> {:error, :list_malformed}
    end
  end
end
