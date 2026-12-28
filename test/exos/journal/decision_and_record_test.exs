defmodule ExOS.Journal.DecisionAndRecordTest do
  @moduledoc """
  An approver's decision and what a provider reports are journaled by different processes.
  Here both wait for the writer at the same time.
  """
  use ExOS.GovernedWriteCase

  import ExOS.GatewayFixtures
  import Ecto.Query, only: [from: 2]

  alias ExOS.{Admission, Journal, Repo}
  alias ExOS.Capability.Approval
  alias ExOS.Executions.{Decision, Pending}
  alias ExOS.Journal.{Entry, Replay, Routed, Writer}

  @provider %{id: "exos-containers-gateway", label: "docker"}
  # The provider's own clock is far ahead. A decision must not take it for the host's.
  @ahead 4_102_444_800_000

  for first <- [:decision, :record] do
    test "a #{first} that comes first is first in the journal", %{key: key} do
      id = submitted(key)
      claims = claims(%{"method" => "POST", "path" => "/build"})
      {:ok, %{journal_sequence: admission}} = Admission.admit(signed_request(claims, key))
      {:ok, before} = Journal.verify_chain()

      record = fn ->
        outcome = %{"type" => "outcome", "id" => 1, "sequence" => admission, "status" => 200}
        {:ok, :recorded} = Routed.record(@provider, Map.put(outcome, "ended_at", @ahead))
      end

      start = fn ->
        start = %{"type" => "start", "id" => 2, "start" => "start-of-provider"}
        {:ok, :recorded} = Routed.record(@provider, Map.put(start, "started_at", @ahead))
      end

      refuse = fn -> {:ok, :gap} = Routed.refuse(@provider, %{"type" => "none", "id" => 3}) end
      decide = fn -> {:ok, :approve} = decide(id) end

      calls =
        case unquote(first) do
          :decision -> [decide, record, start, refuse]
          :record -> [record, start, refuse, decide]
        end

      together(calls)
      assert ended(id) == "succeeded"

      # All of them are there once, in the order in which they reached the writer.
      kinds = %{record => "routed_outcome", decide => "approval_decided"}
      expected = Enum.map(calls, &Map.get(kinds, &1, "journal"))
      entries = Repo.all(from e in Entry, where: e.sequence > ^before, order_by: e.sequence)

      assert expected ==
               for(
                 e <- entries,
                 e.kind in ~w(routed_outcome approval_decided journal),
                 do: e.kind
               )

      times = Enum.map(entries, & &1.recorded_at)
      assert times == Enum.sort(times)
      assert List.last(times) < @ahead

      # The chain holds, and the write's states still follow from the journal.
      last = List.last(entries).sequence
      assert {:ok, ^last} = Journal.verify_chain()
      assert {:ok, ^last} = Replay.verify()
    end
  end

  defp decide(id) do
    owner = %{
      gateway: "macus",
      principal: "owner",
      target: host_id(),
      scopes: ["approvals.decide"],
      api_version: "1",
      generation: nil,
      deadline: now() + 60_000
    }

    plan = Repo.get!(Approval, id).plan_sha256
    body = %{"step_id" => "create", "plan_sha256" => plan, "decision" => "approve"}
    {:ok, decision} = Decision.parse(body)
    Pending.decide(owner, id, decision)
  end

  # Stops the writer until every call waits for it, one behind the other.
  defp together(calls) do
    writer = Process.whereis(Writer)
    :ok = :sys.suspend(writer)

    tasks =
      for {call, waiting} <- Enum.with_index(calls, 1) do
        task = Task.async(call)

        wait_until(fn ->
          Process.info(writer, :message_queue_len) == {:message_queue_len, waiting}
        end)

        task
      end

    :ok = :sys.resume(writer)
    Task.await_many(tasks)
  end

  defp wait_until(condition, attempts \\ 200) do
    cond do
      condition.() -> :ok
      attempts == 0 -> flunk("the condition was not met")
      true -> Process.sleep(10) && wait_until(condition, attempts - 1)
    end
  end
end
