defmodule ExOS.Web.GatewayChannel do
  @moduledoc """
  Signed channel joins and renewals. No event producer is wired here.
  Contexts must authorize visibility per event before delivering any data.
  """

  use Phoenix.Channel, log_join: false, log_handle_in: false

  alias ExOS.Admission
  alias ExOS.Admission.Error

  @impl true
  def join(topic, params, socket) do
    with {:ok, cursor} <- cursor(params),
         {:ok, socket} <- authorize(topic, params, assign(socket, :cursor, cursor)) do
      {:ok, socket}
    else
      {:error, error} -> {:error, Error.to_map(error)}
    end
  end

  @impl true
  def handle_in("renew", params, socket) do
    if expired?(socket) do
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
  def handle_info({:timeout, ref, :expire}, %{assigns: %{timer: ref}} = socket),
    do: {:stop, :normal, socket}

  # A cancelled timer may already have sent its message.
  def handle_info({:timeout, _, :expire}, socket), do: {:noreply, socket}

  defp cursor(%{"after" => n}) when n in 0..9_007_199_254_740_991, do: {:ok, n}
  defp cursor(%{"after" => _}), do: {:error, Error.new(:request_mismatch, field: "path")}
  defp cursor(_), do: {:ok, nil}

  defp authorize(topic, params, socket) when is_map(params) do
    %{upgrade: upgrade, cursor: cursor} = socket.assigns

    if Map.get(params, "after", cursor) === cursor do
      with {:ok, admitted} <- Admission.join(upgrade, topic, cursor, params["assertion"]) do
        schedule(socket, admitted.assertion)
      end
    else
      {:error, Error.new(:request_mismatch, field: "path")}
    end
  end

  defp authorize(_, _, _), do: {:error, Error.new(:assertion_malformed)}

  defp schedule(socket, assertion) do
    remaining = assertion.deadline - System.os_time(:millisecond)

    if remaining > 0 and not expired?(socket) do
      if timer = socket.assigns[:timer], do: Process.cancel_timer(timer)
      timer = :erlang.start_timer(remaining, self(), :expire)
      {:ok, assign(socket, assertion: assertion, timer: timer)}
    else
      {:error, Error.new(:assertion_expired)}
    end
  end

  defp expired?(%{assigns: %{assertion: assertion, timer: timer}}),
    do: assertion.deadline <= System.os_time(:millisecond) or Process.read_timer(timer) == false

  defp expired?(_), do: false
end
