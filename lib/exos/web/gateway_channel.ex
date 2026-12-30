defmodule ExOS.Web.GatewayChannel do
  @moduledoc """
  Signed channel joins and renewals. Execution progress is pulled from the
  committed journal so replay cannot race a live broadcast.
  """

  use Phoenix.Channel, log_join: false, log_handle_in: false
  require Logger

  alias ExOS.Admission
  alias ExOS.Admission.Error
  alias ExOS.Executions.Events
  alias ExOS.Journal.Filter

  @poll_ms 250
  # A stream survives failed reads of the database for this long.
  @outage_ms 5_000

  # A topic can have subscribers with different rights. Never fastlane a
  # broadcast past the individual delivery checks.
  intercept ["execution", "approval"]

  @impl true
  def handle_out(_, _, socket), do: {:noreply, socket}

  @impl true
  def join(topic, params, socket) do
    with {:ok, cursor} <- cursor(params),
         {:ok, namespace, filter} <- filter(topic, params),
         socket = assign(socket, cursor: cursor, namespace: namespace, filter: filter),
         {:ok, socket} <- authorize(topic, params, socket),
         :ok <- continuous(socket, cursor) do
      send(self(), :start_stream)
      position = cursor || socket.assigns.admitted.journal_sequence
      {:ok, assign(socket, position: position, outage: nil)}
    else
      {:error, error} -> {:error, Error.to_map(error)}
      {:unavailable, _} -> {:error, unavailable()}
    end
  end

  @impl true
  def handle_in("renew", params, socket) do
    with false <- expired?(socket),
         :ok <- permitted(socket.assigns.admitted, socket.topic),
         {:ok, updated} <- authorize(socket.topic, params, socket) do
      {:reply, :ok, updated}
    else
      {:error, %Error{} = error} -> {:reply, {:error, Error.to_map(error)}, socket}
      # The stream keeps its deadline. Its own reads decide whether it stays open.
      {:unavailable, error} -> {:reply, {:error, unavailable()}, outage(socket, error)}
      _ -> {:stop, :normal, socket}
    end
  end

  def handle_in(_, _, socket),
    do: {:reply, {:error, Error.to_map(Error.new(:unknown_route))}, socket}

  @impl true
  def handle_info(:start_stream, socket) do
    # Phoenix subscribes every joined channel to its public topic. This
    # private stream only accepts events from the persisted projection.
    Phoenix.PubSub.unsubscribe(socket.pubsub_server, socket.topic)
    poll(socket)
  end

  def handle_info(:poll, socket), do: poll(socket)

  def handle_info({:timeout, ref, :expire}, %{assigns: %{timer: ref}} = socket),
    do: {:stop, :normal, socket}

  # A cancelled timer may already have sent its message.
  def handle_info({:timeout, _, :expire}, socket), do: {:noreply, socket}

  # Workload snapshots belong to the provider. Until then these joins
  # retain their admission and expiry behavior without an event source.
  defp poll(%{topic: "workloads:" <> _} = socket), do: {:noreply, socket}

  defp poll(socket) do
    %{assertion: a, position: position, filter: filter} = socket.assigns

    with false <- expired?(socket),
         {:ok, page} <- Events.page(a, socket.topic, position, filter),
         true <- active?(socket),
         {:ok, next} <- deliver(socket, page, position) do
      Process.send_after(self(), :poll, if(page.more, do: 10, else: @poll_ms))
      {:noreply, assign(socket, position: next, outage: nil)}
    else
      {:unavailable, error} ->
        retry(socket, error)

      {:unavailable, error, next} ->
        socket |> assign(:position, next) |> retry(error)

      {:gap, through} ->
        close_with_gap(socket, through)

      # What is left of the page was read with grants that have changed since.
      {:reread, next} ->
        send(self(), :poll)
        {:noreply, assign(socket, :position, next)}

      _ ->
        {:stop, :normal, socket}
    end
  end

  # The signed join binds its cursor, so only a new join can start elsewhere.
  defp close_with_gap(socket, through) do
    case Events.allowed(socket.assigns.assertion, socket.topic) do
      {:unavailable, error} ->
        retry(socket, error)

      allowed ->
        if allowed == :ok and active?(socket),
          do: push(socket, "gap", Error.to_map(gap(through)))

        {:stop, :normal, socket}
    end
  end

  # A failed read says nothing about the caller's grants, so the stream keeps its position
  # and sends nothing. The deadline and the signing key do not depend on the database.
  defp retry(socket, error) do
    socket = outage(socket, error)

    cond do
      not active?(socket) ->
        {:stop, :normal, socket}

      now() - socket.assigns.outage < @outage_ms ->
        Process.send_after(self(), :poll, @poll_ms)
        {:noreply, socket}

      true ->
        push(socket, "unavailable", unavailable())
        {:stop, :normal, socket}
    end
  end

  # When the current outage began. Only its first failure is logged, and only by its type.
  defp outage(%{assigns: %{outage: nil}} = socket, error) do
    Logger.warning("An event stream cannot read the database: #{inspect(error)}")
    assign(socket, :outage, now())
  end

  defp outage(socket, _), do: socket

  defp unavailable, do: Error.to_map(Error.new(:journal_unavailable))
  defp now, do: System.monotonic_time(:millisecond)

  # Only for a join. A renewal repeats the original cursor, which a cut may have passed.
  defp continuous(%{topic: "workloads:" <> _}, _), do: :ok
  defp continuous(_, nil), do: :ok

  defp continuous(%{assigns: %{admitted: admitted}} = socket, cursor) do
    with {:gap, through} <- Events.continuous(socket.topic, cursor) do
      Admission.refused(admitted, :activity_gap)
      {:error, gap(through)}
    end
  rescue
    _ -> {:error, Error.new(:journal_unavailable)}
  end

  defp gap(through), do: Error.new(:activity_gap, pruned_through: through)

  defp deliver(_, %{events: [], after: next}, _), do: {:ok, next}

  defp deliver(socket, %{events: [event | rest], rights: rights} = page, position) do
    {name, payload} = event

    # The deadline and the signing key come last, because the first check reads the database.
    with {:ok, ^rights, readable} <-
           Events.check(socket.assigns.assertion, socket.topic, event),
         true <- active?(socket) do
      if readable, do: push(socket, name, payload)
      deliver(socket, %{page | events: rest}, payload.sequence)
    else
      {:ok, _, _} -> {:reread, position}
      {:unavailable, error} -> {:unavailable, error, position}
      _ -> :stop
    end
  end

  defp active?(socket) do
    Admission.current_join?(socket.assigns.admitted, socket.topic) and not expired?(socket)
  end

  defp permitted(admitted, topic) do
    cond do
      not Admission.current_join?(admitted, topic) -> :denied
      String.starts_with?(topic, "workloads:") -> :ok
      true -> Events.allowed(admitted.assertion, topic)
    end
  end

  defp cursor(%{"after" => n}) when n in 0..9_007_199_254_740_991, do: {:ok, n}
  defp cursor(%{"after" => _}), do: {:error, Error.new(:request_mismatch, field: "path")}
  defp cursor(_), do: {:ok, nil}

  # Only the feed of a target can be limited, and its topic names the target.
  defp filter("activity:" <> _, %{"namespace" => name}) when is_binary(name) do
    case Filter.new(name, nil) do
      {:ok, filter} -> {:ok, name, filter}
      _ -> {:error, Error.new(:request_mismatch, field: "path")}
    end
  end

  defp filter(_, %{"namespace" => _}), do: {:error, Error.new(:request_mismatch, field: "path")}
  defp filter(_, _), do: {:ok, nil, nil}

  # A renewal can leave out what the join named, but cannot change it.
  defp authorize(topic, params, socket) when is_map(params) do
    %{upgrade: upgrade, cursor: cursor, namespace: namespace} = socket.assigns
    asked = {Map.get(params, "after", cursor), Map.get(params, "namespace", namespace)}

    if asked === {cursor, namespace} do
      query =
        for {name, value} when value != nil <- [after: cursor, namespace: namespace],
            do: "#{name}=#{value}"

      with {:ok, admitted} <-
             Admission.join(upgrade, topic, Enum.join(query, "&"), params["assertion"]) do
        schedule(socket, admitted)
      end
    else
      {:error, Error.new(:request_mismatch, field: "path")}
    end
  end

  defp authorize(_, _, _), do: {:error, Error.new(:assertion_malformed)}

  defp schedule(socket, admitted) do
    assertion = admitted.assertion
    permitted = permitted(admitted, socket.topic)
    remaining = assertion.deadline - System.os_time(:millisecond)

    cond do
      remaining <= 0 or expired?(socket) ->
        {:error, Error.new(:assertion_expired)}

      match?({:unavailable, _}, permitted) ->
        permitted

      permitted != :ok ->
        Admission.refused(admitted, :unknown_route)
        {:error, Error.new(:unknown_route)}

      true ->
        if old = socket.assigns[:timer], do: Process.cancel_timer(old)
        timer = :erlang.start_timer(remaining, self(), :expire)
        {:ok, assign(socket, admitted: admitted, assertion: assertion, timer: timer)}
    end
  end

  defp expired?(%{assigns: %{assertion: assertion, timer: timer}}),
    do: assertion.deadline <= System.os_time(:millisecond) or Process.read_timer(timer) == false

  defp expired?(_), do: false
end
