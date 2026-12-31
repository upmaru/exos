defmodule ExOS.Normals.Capacity do
  @moduledoc """
  Admission for planned provider writes on targets with a baseline capacity.
  Read outside the journal writer, count outstanding creates inside it. A
  preview can ask a person without a comparison, but cannot authorize a write.
  """

  alias ExOS.Normals.Reservations
  alias ExOS.Policy
  alias ExOS.Policy.Store
  alias ExOS.Providers.{Usage, Writes}

  @unavailable {:error, %{"policy_reason" => "usage_unavailable"}}

  def deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  # Never seal the sample or keep it with the plan while waiting for a person.
  # The watermark must precede the first byte of the request for usage.
  def sample(%{submission: %{write: %Writes{} = write}} = resolved, stage, deadline) do
    request = resolved.request

    with {:ok, policy} <- Store.current(),
         :ok <- Policy.check_namespace(policy, request, request.operation, request.namespace),
         {_, _} <- scope(policy, resolved),
         {:ok, sequence} <- Reservations.watermark(),
         left = deadline - System.monotonic_time(:millisecond),
         {:ok, usage} <- Usage.fetch(write, left) do
      Map.put(resolved, :sample, {stage, sequence, usage})
    else
      _ -> Map.delete(resolved, :sample)
    end
  end

  def sample(resolved, _, _), do: resolved

  def scope(%Policy{mode: :baseline, layers: [baseline, _]}, %{
        submission: %{write: %Writes{contract: %{effects: :planned}}},
        request: %{target: target}
      }) do
    with %{} = room <- Enum.find(baseline.capacity, &(&1.target == target)) do
      names =
        for grant <- baseline.grants,
            target in grant.targets,
            name <- grant.namespaces,
            uniq: true,
            do: name

      {room, names}
    end
  end

  def scope(_, _), do: nil

  # Only in the writer after the policy allowed the complete plan. A new
  # capacity or a newly opened namespace can invalidate an earlier read.
  def check(policy, resolved, stage) do
    case scope(policy, resolved) do
      nil -> uncapped(policy, resolved, stage)
      {room, names} -> check_room(resolved, stage, room, names)
    end
  end

  # A later baseline can set a capacity while this write is still running
  # or indeterminate. Preserve the known amounts without requiring a report
  # or changing what an uncapped policy permits.
  defp uncapped(
         %Policy{mode: :baseline},
         %{
           submission: %{write: %Writes{contract: %{effects: :planned}}},
           request: %{limits: limits}
         },
         :admit
       ) do
    if complete?(limits), do: {:ok, %{"reservation" => limits}}, else: {:ok, %{}}
  end

  defp uncapped(_, _, _), do: {:ok, %{}}

  defp complete?(limits),
    do: Usage.amounts?(limits) and Enum.all?(limits, fn {_, n} -> n > 0 end)

  defp check_room(%{request: request, submission: submission} = resolved, stage, room, names) do
    write = submission.write
    limits = request.limits

    with true <- complete?(limits),
         {^stage, sequence, usage} <- resolved[:sample],
         true <- write.binding.guard == submission.guard,
         {:ok, held} <- Reservations.totals(sequence, request.target, names, :providers),
         {:ok, report} <- Usage.for_write(usage, write, names) do
      check_totals(stage, room, limits, held, report["namespaces"])
    else
      {:error, {:reservation_unknown, sequence}} ->
        {:error, %{"policy_reason" => "reservation_unknown", "reservation_intent" => sequence}}

      {:error, :journal_unavailable} ->
        {:error, %{"policy_reason" => "reservation_unavailable"}}

      _ ->
        missing(stage, room, limits, resolved)
    end
  end

  # An absent report tells us nothing about existing commitments. The
  # requested size alone can still prove that the create would never fit.
  defp missing(stage, room, limits, resolved) do
    exceeded =
      for {field, _, cap} <- bounds(room),
          is_integer(limits[field]),
          limits[field] > cap,
          into: %{} do
        {field, %{"requested" => limits[field], "limit" => cap}}
      end

    cond do
      exceeded != %{} ->
        refuse(exceeded)

      # Never seal a comparison that became stale in the writer queue.
      stage == :preview and complete?(limits) and not compared_sample?(resolved) ->
        {:ok, %{}}

      true ->
        @unavailable
    end
  end

  defp compared_sample?(resolved),
    do: is_map_key(resolved, :sample) and is_map_key(resolved, :comparison)

  defp bounds(room) do
    [
      {"memory_bytes", "memory_running_bytes", room.memory_bytes},
      {"disk_bytes", "disk_bytes", room.disk_bytes}
    ]
  end

  # Only the operator can see the unlinked capability_denied entry.
  defp refuse(exceeded),
    do: {:error, %{"policy_reason" => "capacity_exceeded", "capacity" => exceeded}}

  defp check_totals(stage, room, limits, held, namespaces) do
    exceeded =
      for {field, counter, cap} <- bounds(room),
          used = Enum.sum_by(held, fn {name, _} -> namespaces[name][counter] end),
          reserved = Enum.sum_by(held, fn {_, amounts} -> amounts[field] end),
          used + reserved + limits[field] > cap,
          into: %{} do
        {field,
         %{
           "used" => used,
           "reserved" => reserved,
           "requested" => limits[field],
           "limit" => cap,
           "left" => max(cap - used - reserved, 0)
         }}
      end

    cond do
      exceeded != %{} ->
        refuse(exceeded)

      stage == :admit ->
        {:ok, %{"reservation" => limits}}

      true ->
        {:ok, %{}}
    end
  end
end
