defmodule ExOS.Normals.Reservations do
  @moduledoc false
  import Ecto.Query

  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.{Journal, Repo}
  alias ExOS.Journal.{Cut, Entry, Projection, Writer}
  alias ExOS.Policy.Document

  @zero %{"instances" => 0, "cpu" => 0, "memory_bytes" => 0, "disk_bytes" => 0}
  @max_integer 9_007_199_254_740_991
  @unavailable {:error, :journal_unavailable}

  # Take this immediately before asking for usage, outside the writer. A sequence
  # orders admissions and their outcomes even when they share a clock reading.
  @spec watermark() :: {:ok, non_neg_integer()} | {:error, :journal_unavailable}
  def watermark do
    {:ok, Repo.aggregate(Entry, :max, :sequence) || 0}
  rescue
    _ -> @unavailable
  catch
    :exit, _ -> @unavailable
  end

  # Only inside the transaction that will append the intent. The baseline supplies
  # all namespaces on this target, across principals. Use :providers to include
  # all planned writes, even after their operation or registration disappears.
  @spec totals(non_neg_integer(), String.t(), [String.t()], [String.t()] | :providers) ::
          {:ok, %{String.t() => map()}}
          | {:error, :journal_unavailable | :stale_usage | {:reservation_unknown, pos_integer()}}
  def totals(sequence, target, names, operations) do
    with true <- self() == Process.whereis(Writer) and Repo.in_transaction?(),
         true <- Document.value?(:targets, target),
         true <-
           valid?(:namespaces, names) and
             (operations == :providers or valid?(:operations, operations)),
         :ok <- retained(sequence) do
      target
      |> admitted(names, operations, sequence)
      |> Repo.stream()
      |> Enum.reduce_while({:ok, Map.new(names, &{&1, @zero})}, &count(&1, &2, operations))
    else
      false -> @unavailable
      error -> error
    end
  end

  defp valid?(field, [_ | _] = values), do: Enum.all?(values, &Document.value?(field, &1))
  defp valid?(_, _), do: false

  # An unfinished execution cannot be cut. One that ended during the read
  # could have gone with its intent, so that sample must be discarded.
  defp retained(sequence) do
    with {:ok, latest} <- watermark() do
      if is_integer(sequence) and Cut.current().sequence <= sequence and sequence <= latest,
        do: :ok,
        else: {:error, :stale_usage}
    end
  end

  # One row per intent. A late receipt can settle an indeterminate outcome.
  # Until then it still holds its place, as does anything that ended after
  # the sample began, even if the whole create happened during the read.
  defp admitted(target, names, operations, sequence) do
    from(x in Execution,
      where:
        x.current_state == "running" or x.current_state == "indeterminate" or
          (x.journal_sequence > ^sequence and not is_nil(x.intent_sequence)),
      where: x.governed == "write" and x.target == ^target and x.namespace in ^names,
      left_join: intent in Entry,
      on: intent.sequence == x.intent_sequence,
      select: {x, intent}
    )
    |> filter_operations(operations)
  end

  defp filter_operations(query, :providers), do: query
  defp filter_operations(query, operations), do: where(query, [x], x.operation_id in ^operations)

  defp count({execution, %Entry{kind: "capability_intent"} = intent}, {:ok, totals}, operations) do
    Projection.verify!(execution, Projection.load(Execution, execution.id))
    metadata = Journal.metadata(intent)

    cond do
      operations != :providers ->
        add(metadata, totals, execution.namespace)

      is_map(metadata["provider"]) and not Map.has_key?(metadata, "reservation") ->
        {:halt, {:error, {:reservation_unknown, intent.sequence}}}

      is_map(metadata["provider"]) ->
        add(metadata, totals, execution.namespace)

      module_write?(metadata, intent.sequence) ->
        {:cont, {:ok, totals}}

      true ->
        {:halt, @unavailable}
    end
  end

  defp count(_, _, _), do: {:halt, @unavailable}

  # Only a governed module gets a proof for replanning on its approval
  # request. Verify that request belongs to this intent before excluding
  # anything. A provider marker missing from the intent proves nothing.
  defp module_write?(%{"approval_id" => id, "execution_id" => id} = metadata, sequence) do
    with false <- Map.has_key?(metadata, "provider") or Map.has_key?(metadata, "reservation"),
         %Approval{intent_sequence: ^sequence} = approval <- Projection.checked(Approval, id),
         request = Repo.get!(Entry, approval.request_sequence),
         %{"execution_id" => ^id, "replan_sha256" => proof} <- Journal.metadata(request) do
      is_binary(proof) and byte_size(proof) == 64
    else
      _ -> false
    end
  end

  defp module_write?(_, _), do: false

  defp add(metadata, totals, namespace) do
    case metadata do
      %{"reservation" => %{"cpu" => cpu, "memory_bytes" => memory, "disk_bytes" => disk} = limits}
      when map_size(limits) == 3 and cpu in 1..@max_integer and memory in 1..@max_integer and
             disk in 1..@max_integer ->
        amounts = Map.put(limits, "instances", 1)

        {:cont, {:ok, Map.update!(totals, namespace, &sum(&1, amounts))}}

      _ ->
        {:halt, @unavailable}
    end
  end

  defp sum(left, right), do: Map.merge(left, right, fn _, a, b -> a + b end)
end
