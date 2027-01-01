defmodule ExOS.ProviderKit.Listener do
  @moduledoc """
  The one HTTP/1.1 listener of a provider, on its private Unix socket.

  `/provider/...` always goes to the provider protocol. Every other path goes to
  the Cowboy handler that the provider names, so that a raw upgrade such as Incus
  SFTP or Docker attach keeps its own handler on the same socket.

  Options:

    * `:socket` (required) - the socket's path. Its directory must exist, because
      whoever provisions the provider decides which users can reach it.
    * `:provider` (required) - the options of `ExOS.ProviderKit.Router`. Its `:outcomes` gets
      the outcome of each routed request (`ExOS.ProviderKit.Recorder`), and its `:open` is the
      registry of those that are open.
    * `:peers` (required) - the user IDs that may connect.
    * `:routed` - `{handler, options}` for every path outside `/provider`. Without
      it those paths are 404.
    * `:uploads` - `{directory, limit}`: where `ExOS.ProviderKit.Upload` keeps streamed bodies
      until they are verified and served, and the most bytes they may have together. Without
      it they are refused. Only the provider may have access to the directory.
    * `:upgrades` - what `ExOS.ProviderKit.Relay` needs, if the provider has `:outcomes`:
      `:directory` and `:reports_only`, and optionally `:part_ms` and `:flush_ms`, as in
      `ExOS.ProviderKit.Server`.
    * `:mode` - the socket's mode, `0o660` by default.
    * `:name` - the Ranch reference.
  """
  alias ExOS.ProviderKit.{Envelope, NotFound, Observer, PeerCheck, Recorder, Router, Upload}

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  def start_link(opts) do
    socket = Keyword.fetch!(opts, :socket)

    with :ok <- remove_stale(socket),
         {:ok, pid} <- start(opts, socket) do
      # Cowboy bound the socket with the umask, which never lets another user write.
      File.chmod!(socket, Keyword.get(opts, :mode, 0o660))
      {:ok, pid}
    end
  end

  defp start(opts, socket) do
    :ranch_embedded_sup.start_link(
      Keyword.get(opts, :name, __MODULE__),
      :ranch_tcp,
      %{socket_opts: [ip: {:local, socket}, port: 0], connection_type: :supervisor},
      PeerCheck,
      %{
        peers: Keyword.fetch!(opts, :peers),
        cowboy: %{
          env: %{dispatch: dispatch(Keyword.fetch!(opts, :provider), opts[:routed])},
          connection_type: :supervisor,
          protocols: [:http],
          # A routed handler starts only after the body has verified.
          stream_handlers: [Recorder, Upload, :cowboy_stream_h],
          exos_uploads: uploads(opts[:uploads]),
          exos_upgrades: upgrades(opts[:upgrades]),
          exos_outcomes: Keyword.fetch!(opts, :provider)[:outcomes],
          exos_open: Keyword.fetch!(opts, :provider)[:open],
          invalid_response_headers: :error_terminate,
          # Core accepts an assertion of up to 20,480 bytes, and an ordinary one is over
          # Cowboy's 4,096. Cowboy also counts a CR whose LF has not arrived yet.
          max_header_value_length: 20_480 + 1,
          # As in core's own listener. Core accepts a path of up to 8,192 bytes, and
          # Cowboy's default is 8,000 for the whole line.
          max_request_line_length: 10_000,
          # Cowboy must not hang up on a request that still has time.
          idle_timeout: Envelope.longest() + 30_000,
          inactivity_timeout: Envelope.longest() + 30_000
        }
      }
    )
  end

  defp uploads(nil), do: nil
  defp uploads({directory, limit}), do: Upload.uploads(directory, limit)

  defp upgrades(nil), do: nil
  defp upgrades(given), do: Map.merge(%{part_ms: 60_000, flush_ms: 30_000}, given)

  defp dispatch(provider, routed) do
    provider = Router.init(provider)
    {handler, options} = routed || {NotFound, []}

    :cowboy_router.compile([
      {:_,
       [
         {"/provider/observe", Observer, provider},
         {"/provider/[...]", Plug.Cowboy.Handler, {Router, provider}},
         {:_, handler, options}
       ]}
    ])
  end

  # Ranch would delete whatever socket is there, also one that another process serves.
  defp remove_stale(path) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      {:ok, %{type: :other}} -> remove_unserved(path)
      {:ok, _} -> {:error, {:not_a_socket, path}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp remove_unserved(path) do
    case :gen_tcp.connect({:local, path}, 0, [], 500) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        {:error, {:socket_in_use, path}}

      {:error, :econnrefused} ->
        File.rm(path)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
