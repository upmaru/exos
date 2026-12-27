defmodule ExOS.Web.GatewayChannel do
  @moduledoc """
  Signed channel joins and renewals. Execution progress is pulled from the
  committed journal so replay cannot race a live broadcast.
  """

  use Phoenix.Channel, log_join: false, log_handle_in: false

  alias ExOS.Admission
  alias ExOS.Admission.Error
  alias ExOS.Executions.Events

  @poll_ms 250

  # A topic can have subscribers with different rights. Never fastlane a
  # broadcast past the individual delivery checks.
  intercept ["execution", "approval"]

  @impl true
  def handle_out(_, _, socket), do: {:noreply, socket}

  @impl true
  def join(topic, params, socket) do
    with {:ok, cursor} <- cursor(params),
         {:ok, socket} <- authorize(topic, params, assign(socket, :cursor, cursor)),
         :ok <- continuous(socket, cursor) do
      send(self(), :start_stream)
      {:ok, assign(socket, :position, cursor || socket.assigns.admitted.journal_sequence)}
    else
      {:error, error} -> {:error, Error.to_map(error)}
    end
  end

  @impl true
  def handle_in("renew", params, socket) do
    if expired?(socket) or not permitted?(socket.assigns.admitted, socket.topic) do
      {:stop, :normal, socket}
    else
      case authorize(socket.topic, params, socket) do
        {:ok, updated} -> {:reply, :ok, updated}
        {:error, error} -> {:reply, {:error, Error.to_map(error)}, socket}
      end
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
    %{assertion: a, position: position} = socket.assigns

    with false <- expired?(socket),
         {:ok, page} <- Events.page(a, socket.topic, position),
         true <- active?(socket),
         {:ok, next} <- deliver(socket, page, position) do
      Process.send_after(self(), :poll, if(page.more, do: 10, else: @poll_ms))
      {:noreply, assign(socket, :position, next)}
    else
      # The signed join binds its cursor, so only a new join can start elsewhere.
      {:gap, through} ->
        if Events.allowed?(a, socket.topic) and active?(socket),
          do: push(socket, "gap", Error.to_map(gap(through)))

        {:stop, :normal, socket}

      # What is left of the page was read with grants that have changed since.
      {:reread, next} ->
        send(self(), :poll)
        {:noreply, assign(socket, :position, next)}

      _ ->
        {:stop, :normal, socket}
    end
  end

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
      _ -> :stop
    end
  end

  defp active?(socket) do
    Admission.current_join?(socket.assigns.admitted, socket.topic) and not expired?(socket)
  end

  defp permitted?(admitted, topic) do
    Admission.current_join?(admitted, topic) and
      (String.starts_with?(topic, "workloads:") or Events.allowed?(admitted.assertion, topic))
  end

  defp cursor(%{"after" => n}) when n in 0..9_007_199_254_740_991, do: {:ok, n}
  defp cursor(%{"after" => _}), do: {:error, Error.new(:request_mismatch, field: "path")}
  defp cursor(_), do: {:ok, nil}

  defp authorize(topic, params, socket) when is_map(params) do
    %{upgrade: upgrade, cursor: cursor} = socket.assigns

    if Map.get(params, "after", cursor) === cursor do
      with {:ok, admitted} <- Admission.join(upgrade, topic, cursor, params["assertion"]) do
        schedule(socket, admitted)
      end
    else
      {:error, Error.new(:request_mismatch, field: "path")}
    end
  end

  defp authorize(_, _, _), do: {:error, Error.new(:assertion_malformed)}

  defp schedule(socket, admitted) do
    assertion = admitted.assertion
    allowed = permitted?(admitted, socket.topic)
    remaining = assertion.deadline - System.os_time(:millisecond)

    cond do
      remaining <= 0 or expired?(socket) ->
        {:error, Error.new(:assertion_expired)}

      not allowed ->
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
