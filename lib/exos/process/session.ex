defmodule ExOS.Process.Session do
  @moduledoc false

  alias ExOS.Process.Instances

  # The dispatch worker owns the Port and the registration for exactly one
  # invocation. Neither the caller nor a later worker can supply an OS PID.
  def watch(port, %{correlation_id: handle} = context, input) do
    key = scope(context, input)
    {:ok, _} = Registry.register(Instances, key, handle)

    try do
      await(port, handle, nil)
    after
      Registry.unregister(Instances, key)
    end
  end

  # Direct fixture calls outside dispatch have no authenticated owner.
  def watch(port, _, _), do: await(port, nil, nil)

  def request(:list, context, input) do
    handles = for {pid, handle} <- instances(context, input), Process.alive?(pid), do: handle

    {:ok,
     %{"handles" => handles |> Enum.sort() |> Enum.take(32), "truncated" => length(handles) > 32}}
  end

  def request(action, context, %{"handle" => handle} = input) do
    case List.keyfind(instances(context, input), handle, 1) do
      {pid, ^handle} -> GenServer.call(pid, {__MODULE__, handle, action}, 3500)
      nil -> {:error, :not_found}
    end
  catch
    :exit, {reason, _} when reason in [:normal, :noproc] -> {:error, :not_found}
    :exit, _ -> {:error, :failed}
  end

  defp instances(context, input), do: Registry.lookup(Instances, scope(context, input))

  defp scope(context, input) do
    {context.gateway, context.principal, context.target, input["workspace"], input["sha256"]}
  end

  # Serialize control frames on this worker's Port. A terminal packet can
  # race either request. Only the native owner can confirm a termination.
  defp await(port, handle, pending) do
    receive do
      {:"$gen_call", {pid, _} = from, {__MODULE__, ^handle, action}}
      when is_binary(handle) and is_nil(pending) and action in [:inspect, :terminate] ->
        if Process.alive?(pid) do
          command(port, action)
          await(port, handle, {action, from})
        else
          await(port, handle, nil)
        end

      {^port, {:data, <<0, ?P, elapsed::64, cpu::64, resident::64>>}} ->
        {:inspect, from} = pending

        GenServer.reply(
          from,
          {:ok,
           %{
             "handle" => handle,
             "elapsed_ms" => elapsed,
             "cpu_us" => cpu,
             "resident_bytes" => resident
           }}
        )

        await(port, handle, nil)

      {^port, {:data, <<0, ?N>>}} ->
        {:inspect, from} = pending
        GenServer.reply(from, {:error, :unavailable})
        await(port, handle, nil)

      {^port, {:data, <<0, packet::binary>>}} ->
        finish(port, packet, handle, pending)

      {^port, {:exit_status, _}} ->
        fail(pending)
    after
      4000 -> fail(pending)
    end
  end

  # The Port can close with its final result already queued. Consume that
  # result even if a concurrent request lost the race to send a command.
  defp command(port, action) do
    Port.command(port, if(action == :inspect, do: "I", else: "T"))
  rescue
    ArgumentError -> :closed
  end

  defp finish(port, packet, handle, pending) do
    receive do
      {^port, {:exit_status, 0}} -> complete(packet, handle, pending)
      {^port, {:exit_status, _}} -> fail(pending)
    after
      1000 -> fail(pending)
    end
  end

  # Preserve the existing v2 launch result (signalled, SIGKILL) and return
  # the same handle on the separately approved termination operation.
  defp complete(<<6, 0, 9, rest::binary>>, handle, {:terminate, from}) do
    GenServer.reply(from, {:ok, %{"handle" => handle, "terminated" => true}})
    {:ok, <<1, 0, 9, rest::binary>>}
  end

  defp complete(packet, _, pending) do
    if pending, do: GenServer.reply(elem(pending, 1), {:error, :not_found})
    {:ok, packet}
  end

  defp fail(pending) do
    if pending, do: GenServer.reply(elem(pending, 1), {:error, :failed})
    {:error, :failed}
  end
end
