defmodule ExOS.Incus.ReceiptFenceTest do
  @moduledoc "At most one native create for an admitted step, whatever is lost."
  use ExUnit.Case, async: true
  # The scripted Incus drops connections by killing them.
  @moduletag :capture_log
  import ExOS.Incus.Fixture
  alias ExOS.Incus.ScriptedIncus, as: Incus
  alias Exqlite.Sqlite3

  @ref %{"operation_id" => Incus.operation(), "project" => "agents"}

  defp receipt!({200, _, %{"receipt" => receipt}}), do: receipt
  defp stage(answer), do: receipt!(answer)["stage"]
  defp error({status, _, %{"error" => %{"kind" => kind}}}), do: {status, kind}

  # A create that waits for the test, and then answers with what the test sends.
  defp held do
    test = self()

    fn _ ->
      send(test, {:creating, self()})
      receive(do: ({:answer, answer} -> answer))
    end
  end

  # Submits in the background and returns once Incus has the create. The provider stops
  # before it can answer.
  defp submitting(provider, admitted) do
    task = Task.async(fn -> catch_error(submit(provider, admitted, 60_000)) end)
    assert_receive {:creating, incus}, 5_000
    {task, incus}
  end

  test "concurrent and later repeats lead to one create" do
    incus = Incus.start(%{create: held()})
    provider = provider(incus)
    admitted = admitted(provider)
    tasks = for _ <- 1..8, do: Task.async(fn -> submit(provider, admitted) end)
    assert_receive {:creating, create}, 5_000
    refute_receive {:creating, _}, 200
    send(create, {:answer, Incus.accepted()})

    stages = tasks |> Task.await_many() |> Enum.map(&stage/1) |> Enum.sort()
    assert stages == ["accepted" | List.duplicate("claimed", 7)]
    assert stage(submit(provider, admitted)) == "accepted"
    assert length(Incus.writes(incus)) == 1
  end

  test "a step cannot be used again for another plan" do
    incus = Incus.start()
    provider = provider(incus)
    assert stage(submit(provider, admitted(provider))) == "accepted"

    other = admitted(provider, input(%{"name" => "db"}))
    assert error(submit(provider, other)) == {409, "receipt_conflict"}
    assert length(Incus.writes(incus)) == 1
  end

  test "a plan that ExOS did not admit is not sent" do
    incus = Incus.start()
    provider = provider(incus)
    {submission, digest} = admitted(provider)
    changed = put_in(submission, ["plan", "config", "limits.cpu"], "64")
    assert error(submit(provider, {changed, digest})) == {409, "plan_not_admitted"}
    assert Incus.writes(incus) == []
  end

  for {status, result} <- [{200, "completed"}, {400, "failed"}] do
    test "reading the receipt waits for a create that ends as #{result}" do
      incus = Incus.start()
      provider = provider(incus)
      receipt = receipt!(submit(provider, admitted(provider)))
      assert %{"stage" => "accepted", "native_ref" => @ref, "result" => nil} = receipt
      # The submission itself does not wait, so the reference is on disk at once.
      assert [%{"timeout" => "0"} | _] = waited(incus)
      assert stage(receipt(provider)) == "accepted"

      Incus.change(incus, [:operations, Incus.operation()], {:after_wait, unquote(status)})
      receipt = receipt!(receipt(provider))
      assert %{"stage" => "completed", "native_ref" => @ref, "error" => nil} = receipt
      assert %{"status" => unquote(result), "operation" => %{"err" => _}} = receipt["result"]

      # Incus was asked to wait, for less time than the request had.
      assert Enum.any?(waited(incus), &(String.to_integer(&1["timeout"]) in 2..4))
      assert length(Incus.writes(incus)) == 1
    end
  end

  test "a create that ended at once is completed at once" do
    incus = Incus.start(%{operations: %{Incus.operation() => 200}})
    provider = provider(incus)
    assert stage(submit(provider, admitted(provider))) == "completed"
  end

  test "a connection lost after submission is indeterminate and never repeated" do
    incus = Incus.start(%{create: fn _ -> :hang_up end})
    provider = provider(incus)
    admitted = admitted(provider)

    receipt = receipt!(submit(provider, admitted))
    assert %{"stage" => "indeterminate", "native_ref" => nil} = receipt

    # An instance of that name proves nothing, and Incus is not asked for one.
    provider = restart(provider, incus)
    asked = Incus.requests(incus)
    assert stage(receipt(provider)) == "indeterminate"
    assert stage(submit(provider, admitted)) == "indeterminate"
    assert Incus.requests(incus) == asked
    assert length(Incus.writes(incus)) == 1
  end

  test "a deadline that passes during the create is indeterminate and never repeated" do
    incus = Incus.start(%{create: held()})
    provider = provider(incus)
    admitted = admitted(provider)
    assert stage(submit(provider, admitted, 1_000)) == "indeterminate"
    assert stage(submit(provider, admitted)) == "indeterminate"
    assert length(Incus.writes(incus)) == 1
  end

  test "a step without enough time is not sent" do
    incus = Incus.start()
    provider = provider(incus)
    receipt = receipt!(submit(provider, admitted(provider), 400))
    assert %{"stage" => "not_submitted", "error" => %{"kind" => "deadline_exceeded"}} = receipt
    assert Incus.writes(incus) == []
  end

  test "a wait that is lost after acceptance keeps the native reference" do
    incus = Incus.start(%{operations: %{Incus.operation() => :hang_up}})
    provider = provider(incus)
    receipt = receipt!(submit(provider, admitted(provider)))
    assert %{"stage" => "accepted", "native_ref" => @ref} = receipt
    # Incus cannot be asked, which says nothing about the create.
    assert receipt!(receipt(provider)) == receipt
  end

  test "a provider that restarts after acceptance recovers through the native reference" do
    incus = Incus.start()
    provider = provider(incus)
    admitted = admitted(provider)
    assert stage(submit(provider, admitted)) == "accepted"

    provider = restart(provider, incus)
    Incus.change(incus, [:operations, Incus.operation()], 200)
    receipt = receipt!(receipt(provider))
    assert %{"stage" => "completed", "result" => %{"status" => "completed"}} = receipt
    assert receipt!(submit(provider, admitted)) == receipt
    assert length(Incus.writes(incus)) == 1
  end

  test "a provider that restarts during the create leaves it indeterminate" do
    incus = Incus.start(%{create: held()})
    provider = provider(incus)
    admitted = admitted(provider)
    {task, create} = submitting(provider, admitted)

    provider = restart(provider, incus)
    send(create, {:answer, Incus.accepted()})
    Task.await(task)
    assert %{"stage" => "indeterminate", "native_ref" => nil} = receipt!(receipt(provider))
    assert stage(submit(provider, admitted)) == "indeterminate"
    assert length(Incus.writes(incus)) == 1
  end

  test "an operation that Incus forgot is indeterminate" do
    incus = Incus.start()
    provider = provider(incus)
    admitted = admitted(provider)
    submit(provider, admitted)

    Incus.change(incus, [:operations, Incus.operation()], nil)
    assert %{"stage" => "indeterminate", "native_ref" => @ref} = receipt!(receipt(provider))
    assert stage(submit(provider, admitted)) == "indeterminate"
    assert length(Incus.writes(incus)) == 1
  end

  test "a lost or rolled-back state directory authorizes no second create" do
    incus = Incus.start()
    provider = provider(incus)
    before = snapshot(provider)
    admitted = admitted(provider)
    assert stage(submit(provider, admitted)) == "accepted"

    for directory <- [ExOS.ProviderKit.Fixture.directory(), before], reduce: provider do
      provider ->
        provider = restart(provider, incus, directory)
        assert error(receipt(provider)) == {404, "not_found"}
        assert error(submit(provider, admitted)) == {409, "guard_mismatch"}
        provider
    end

    assert length(Incus.writes(incus)) == 1
  end

  # What Incus was asked about the operation, in order.
  defp waited(incus) do
    for {"GET", path, %{"timeout" => _} = query, _} <- Incus.requests(incus),
        String.ends_with?(path, "/wait"),
        do: query
  end

  describe "without anybody who reads the receipt, the provider" do
    setup do
      %{incus: Incus.start(%{operations: %{Incus.operation() => :running}})}
    end

    # An accepted create that Incus is asked about.
    defp followed(incus, opts \\ []) do
      provider = provider(incus, opts)
      admitted = admitted(provider)
      assert stage(submit(provider, admitted)) == "accepted"
      eventually(fn -> Incus.waits(incus) > 0 end)
      {provider, admitted}
    end

    # Only the stored receipt counts, because reading it over the socket asks Incus.
    defp ends_as(provider, stage) do
      eventually(fn -> stored(provider)["stage"] != "accepted" end)
      assert %{"stage" => ^stage, "native_ref" => @ref} = receipt = stored(provider)
      receipt
    end

    defp forgotten(incus), do: Incus.change(incus, [:operations, Incus.operation()], nil)

    for {status, result} <- [{200, "completed"}, {400, "failed"}] do
      test "stores a create that ends as #{result}", %{incus: incus} do
        {provider, admitted} = followed(incus)
        Incus.finish(incus, unquote(status))
        receipt = ends_as(provider, "completed")
        assert %{"error" => nil, "result" => %{"status" => unquote(result)}} = receipt

        # Incus forgets it, and the receipt keeps it, also after a restart.
        forgotten(incus)
        assert receipt!(receipt(provider)) == receipt
        provider = restart(provider, incus)
        assert receipt!(receipt(provider)) == receipt
        assert receipt!(submit(provider, admitted)) == receipt
        assert length(Incus.writes(incus)) == 1
      end
    end

    test "goes on after its own restart, before the end", %{incus: incus} do
      {provider, admitted} = followed(incus)
      provider = restart(provider, incus)
      asked = Incus.waits(incus)
      eventually(fn -> Incus.waits(incus) > asked end)
      assert stored(provider)["stage"] == "accepted"

      Incus.finish(incus)
      receipt = ends_as(provider, "completed")
      forgotten(incus)
      assert receipt!(submit(provider, admitted)) == receipt
      assert length(Incus.writes(incus)) == 1
    end

    test "finds an end while it was away, as long as Incus knows it", %{incus: incus} do
      {provider, _} = followed(incus)
      :ok = stop_supervised(provider.name)
      Incus.finish(incus)
      provider = provider(incus, directory: provider.directory)
      ends_as(provider, "completed")
      assert length(Incus.writes(incus)) == 1
    end

    test "gives up what Incus forgot while it was away", %{incus: incus} do
      {provider, admitted} = followed(incus)
      :ok = stop_supervised(provider.name)
      forgotten(incus)
      # An instance of the planned name is there, and proves nothing.
      assert "web" in Enum.map(Incus.default([:instances]), & &1["name"])
      provider = provider(incus, directory: provider.directory)
      receipt = ends_as(provider, "indeterminate")
      assert %{"result" => nil, "error" => %{"kind" => "unknown_outcome"}} = receipt
      assert receipt!(submit(provider, admitted)) == receipt
      refute Enum.any?(Incus.requests(incus), fn {_, path, _, _} -> path =~ "instances/" end)
      assert length(Incus.writes(incus)) == 1
    end

    test "tries a lost connection again before Incus forgets the end", %{incus: incus} do
      {provider, _} = followed(incus)
      asked = Incus.waits(incus)
      Incus.change(incus, [:operations, Incus.operation()], :hang_up)
      # The wait that was open ends with the connection, and at least one more is refused.
      eventually(fn -> Incus.waits(incus) > asked end)
      assert stored(provider)["stage"] == "accepted"
      Incus.finish(incus)
      ends_as(provider, "completed")
      assert length(Incus.writes(incus)) == 1
    end

    test "gives up a silent connection before Incus forgets the end", %{incus: incus} do
      {provider, _} = followed(incus)
      Incus.finish_silently(incus)
      assert %{"result" => %{"status" => "completed"}} = ends_as(provider, "completed")
      assert length(Incus.writes(incus)) == 1
    end

    test "follows a create again after its state was rolled back to it", %{incus: incus} do
      {provider, admitted} = followed(incus)
      backup = snapshot(provider)
      Incus.finish(incus)
      ends_as(provider, "completed")
      provider = restart(provider, incus, backup)
      ends_as(provider, "completed")
      assert stage(submit(provider, admitted)) == "completed"
      assert length(Incus.writes(incus)) == 1
    end

    test "leaves a create of a replaced binding as it was", %{incus: incus} do
      {provider, admitted} = followed(incus)
      :ok = stop_supervised(provider.name)
      asked = Incus.requests(incus)
      env = %{"EXOS_PROVIDER_GENERATION" => "8"}
      provider = provider(incus, directory: provider.directory, env: env)
      # Until the provider has looked at its stored receipts and follows none of them.
      {_, follower, _, _} =
        List.keyfind(Supervisor.which_children(provider.name), ExOS.ProviderKit.Follower, 0)

      eventually(fn -> :sys.get_state(follower).followed == %{} end)
      Incus.finish(incus)
      assert %{"stage" => "accepted", "generation" => "7"} = receipt!(receipt(provider))
      assert error(submit(provider, admitted)) == {409, "binding_mismatch"}
      assert Incus.requests(incus) == asked
      assert length(Incus.writes(incus)) == 1
    end

    test "follows a create whose answer it can read only in part", %{incus: incus} do
      {202, answer} = Incus.accepted()
      Incus.change(incus, [:create], fn _ -> {202, %{answer | "metadata" => nil}} end)
      {provider, _} = followed(incus)
      Incus.finish(incus)
      ends_as(provider, "completed")
      assert length(Incus.writes(incus)) == 1
    end
  end

  # A backup of the provider's state, in a directory of its own.
  defp snapshot(provider) do
    directory = ExOS.ProviderKit.Fixture.directory()
    {:ok, db} = Sqlite3.open(Path.join(provider.directory, "receipts.sqlite3"))
    :ok = Sqlite3.execute(db, "VACUUM INTO '#{directory}/receipts.sqlite3'")
    :ok = Sqlite3.close(db)
    directory
  end

  for {name, answer, stage, kind} <- [
        {"a refusal by Incus", Incus.refusal(409, "exists"), "not_submitted", "native"},
        {"a refusal of the project", Incus.refusal(403), "not_submitted", "native"},
        {"a server error", Incus.refusal(500), "indeterminate", "unknown_outcome"},
        {"an answer without an operation", {200, %{"type" => "sync", "metadata" => %{}}},
         "indeterminate", "unknown_outcome"}
      ] do
    test "#{name} spends the step as #{stage}" do
      incus = Incus.start(%{create: fn _ -> unquote(Macro.escape(answer)) end})
      provider = provider(incus)
      admitted = admitted(provider)
      receipt = receipt!(submit(provider, admitted))
      assert receipt["stage"] == unquote(stage)
      assert receipt["error"]["kind"] == unquote(kind)
      assert receipt!(submit(provider, admitted)) == receipt
      assert length(Incus.writes(incus)) == 1
    end
  end
end
