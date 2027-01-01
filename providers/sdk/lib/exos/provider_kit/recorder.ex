defmodule ExOS.ProviderKit.Recorder do
  @moduledoc """
  Reports one outcome to `ExOS.ProviderKit.Outcomes` for every routed request, whether or not
  its handler ran, and however it ended.

  This Cowboy stream handler stands in front of `ExOS.ProviderKit.Upload`, so it sees the
  answer that is sent, from the handler or from the SDK. `Upload` tells it when the handler
  starts, with the verified body. Then:

    * **The handler did not start.** The outcome has the status that was sent, or none.
    * **It started.** The outcome also has the request's body, and the answer as far as it
      was given. The answer to a `GET`, `HEAD` or `OPTIONS` is only counted. A handler that
      crashes has the 500 that Cowboy sends for it.
    * **The connection is upgraded**, before there was an answer. There is no outcome.
      `ExOS.ProviderKit.Relay` reports the opening and the closing instead. A request that did
      not ask for an upgrade gets none: its connection closes, and its outcome has no status.

  Bodies are sealed when the request ends, to the reader key of that moment. The report
  comes after `Upload` has given its room back, because the outcome may need that room on a
  full disk.

  At an ordinary stop `ExOS.ProviderKit.Drain` ends the requests that are open. They are
  reported as they are, and their connections close without an answer: Cowboy would send
  `204` for a request that it stops, and nobody knows how it ended.
  """
  @behaviour :cowboy_stream

  require Logger
  alias ExOS.ProviderKit.{Body, Outcomes, Relay, Routed}

  @impl true
  def init(id, req, opts) do
    record =
      if opts[:exos_outcomes] && Routed.request?(req) do
        %{
          outcomes: opts[:exos_outcomes],
          open: opts[:exos_open],
          sequence: Routed.sequence(req),
          changes?: Routed.changes?(req),
          request: nil,
          status: nil,
          answer: Body.new(),
          resource: nil,
          upgrade: upgrade(id, req, opts)
        }
      end

    if stopping?(id, record), do: stop(record)
    id |> :cowboy_stream.init(plain(req, record), opts) |> watch(record)
  end

  # What `ExOS.ProviderKit.Relay` needs, if the request asks for an upgrade.
  defp upgrade(id, req, opts) do
    if Routed.upgrade?(req) do
      upgrades = opts.exos_upgrades
      kind = if upgrades.reports_only.(req), do: :reports, else: :transfer
      upgrades |> Map.take([:directory, :part_ms, :flush_ms]) |> Map.merge(%{id: id, kind: kind})
    end
  end

  # A WebSocket whose messages are compressed could not be recorded.
  defp plain(req, %{upgrade: %{}}),
    do: %{req | headers: Map.delete(req.headers, "sec-websocket-extensions")}

  defp plain(req, _), do: req

  @impl true
  def data(id, fin, data, {record, next}),
    do: id |> :cowboy_stream.data(fin, data, next) |> watch(record)

  @impl true
  def info(_, {:exos_created, resource}, {%{} = record, next}) do
    if Outcomes.resource?(resource) do
      {[], {%{record | resource: resource}, next}}
    else
      Logger.error("The resource of request #{record.sequence} has an ID that ExOS refuses.")
      {[], {record, next}}
    end
  end

  def info(_, {:exos_created, _}, state), do: {[], state}

  # Whatever the provider said of the route, this needs a reader key.
  def info(_, :exos_terminal, {%{upgrade: %{}} = record, next}),
    do: {[], {put_in(record.upgrade.kind, :terminal), next}}

  def info(_, :exos_terminal, state), do: {[], state}
  def info(_, :exos_stop, {%{} = record, _}), do: stop(record)

  def info(id, message, {record, next}),
    do: id |> :cowboy_stream.info(message, next) |> watch(record)

  @impl true
  def terminate(id, reason, {record, next}) do
    # Of an upgraded connection the relay does both.
    ended? = record != nil and not upgraded?(reason, record)
    if ended? && record.open, do: Registry.unregister_match(record.open, :open, id)
    # First, so that the outcome can have the room of the upload.
    :cowboy_stream.terminate(id, reason, next)
    if ended?, do: report(record)
  end

  @impl true
  def early_error(id, reason, request, response, opts),
    do: :cowboy_stream.early_error(id, reason, request, response, opts)

  # Cowboy sends its 101 only if there is no answer yet. A library also switches the protocol
  # to cut off an answer that has begun.
  defp upgraded?(reason, record), do: reason == :switch_protocol and record.status == nil

  # It is registered before it looks, and `Drain` says so before it looks for requests.
  defp stopping?(id, %{open: open}) when open != nil do
    {:ok, _} = Registry.register(open, :open, id)
    Registry.meta(open, :stopping) == {:ok, true}
  end

  defp stopping?(_, _), do: false

  # The connection's own process runs this, and the handler is linked to it.
  @spec stop(map()) :: no_return()
  defp stop(record) do
    report(record)
    Process.exit(self(), :kill)
    # The signal is not always there at once.
    receive do: (:never -> exit(:kill))
  end

  defp watch({commands, next}, nil),
    do: {Enum.reject(commands, &match?({:exos_started, _}, &1)), {nil, next}}

  defp watch({commands, next}, record) do
    {commands, record} =
      Enum.flat_map_reduce(commands, record, fn
        {:exos_started, body}, record -> {[], %{record | request: body}}
        {:switch_protocol, _, _, _} = switch, %{status: nil} -> {[relay(switch, record)], record}
        command, record -> {[command], see(command, record)}
      end)

    {commands, {record, next}}
  end

  # Nobody asked for it, so nothing has checked that it may be served.
  defp relay(_, %{upgrade: nil} = record), do: stop(record)

  defp relay({:switch_protocol, headers, module, state}, record) do
    websocket = headers |> Map.get("upgrade", "") |> IO.iodata_to_binary() |> String.downcase()

    info =
      record
      |> Map.take([:outcomes, :open, :sequence, :request])
      |> Map.merge(record.upgrade)
      |> Map.put(:websocket, websocket == "websocket")

    {:switch_protocol, headers, Relay, {module, state, info}}
  end

  # Cowboy sends an error only if there is no answer yet.
  defp see({kind, status, _, body}, %{status: nil} = record)
       when kind in [:response, :error_response],
       do: answered(%{record | status: :cow_http.status_to_integer(status)}, body)

  defp see({:headers, status, _}, %{status: nil} = record),
    do: %{record | status: :cow_http.status_to_integer(status)}

  defp see({:data, _, data}, record), do: answered(record, data)
  defp see(_, record), do: record

  # An answer of the SDK itself is not part of the outcome.
  defp answered(%{request: nil} = record, _), do: record
  defp answered(record, data), do: %{record | answer: add(record, data)}

  defp add(%{changes?: false, answer: answer}, data),
    do: %{answer | length: answer.length + size(data)}

  defp add(%{answer: answer}, {:sendfile, offset, size, path}) do
    case :file.open(path, [:raw, :binary, :read]) do
      {:ok, file} ->
        answer = add_file(answer, file, offset, size)
        :file.close(file)
        answer

      # Cowboy cannot send it either.
      _ ->
        answer
    end
  end

  defp add(%{answer: answer}, data), do: Body.add(answer, data)

  defp add_file(answer, file, offset, size) when size > 0 do
    case :file.pread(file, offset, min(size, 65_536)) do
      {:ok, bytes} ->
        read = byte_size(bytes)
        answer |> Body.add(bytes) |> add_file(file, offset + read, size - read)

      _ ->
        answer
    end
  end

  defp add_file(answer, _, _, _), do: answer

  defp size({:sendfile, _, size, _}), do: size
  defp size(data), do: IO.iodata_length(data)

  # Without a sequence the request was refused, and ExOS could not match its outcome.
  defp report(%{sequence: nil}), do: :ok

  defp report(%{outcomes: outcomes, sequence: sequence} = record) do
    Outcomes.report(outcomes, sequence, record.status, details(record))
  catch
    # Cowboy would log the state with the error, and the state has bytes of the bodies.
    _, _ -> Logger.error("The outcome of request #{sequence} could not be reported.")
  end

  defp details(%{request: nil}), do: %{}

  defp details(record) do
    reader = Outcomes.reader(record.outcomes)

    request =
      if record.request.length > 0,
        do: %{request: Body.describe(record.request, reader)},
        else: %{}

    request
    |> Map.merge(if record.status, do: %{response: response(record, reader)}, else: %{})
    |> Map.put(:resource, record.resource)
  end

  defp response(%{changes?: false, answer: answer}, _), do: %{"length" => answer.length}
  defp response(%{answer: answer}, reader), do: Body.describe(answer, reader)
end
