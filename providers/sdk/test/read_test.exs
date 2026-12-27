defmodule ExOS.Provider.ReadTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  import ExOS.Provider.Fixture
  alias ExOS.Provider.{Digest, Receipts}

  defp error({status, _, %{"error" => %{"kind" => kind}}}), do: {status, kind}
  defp soon(ms), do: [{"exos-deadline", "#{System.system_time(:millisecond) + ms}"}]

  # A read that tells the test where it runs and waits for its answer.
  defp waiting(test) do
    fn _, _ ->
      send(test, {:reader, self()})
      receive(do: ({:answer, data} -> {:ok, %{"data" => data}}))
    end
  end

  defp part(provider, name), do: Module.concat(provider.name, name)

  defp eventually(done?, tries \\ 200) do
    unless done?.() do
      assert tries > 0
      Process.sleep(10)
      eventually(done?, tries - 1)
    end
  end

  # Every file with its content and the time it last changed in any way.
  defp state(provider) do
    for name <- File.ls!(provider.directory), name != "http.sock", into: %{} do
      path = Path.join(provider.directory, name)
      {name, {File.read!(path), File.stat!(path, time: :posix)}}
    end
  end

  test "a read is answered with its result alone" do
    provider = provider()
    assert {200, headers, %{"result" => %{"data" => "stored"}} = body} = read_thing(provider)
    assert map_size(body) == 1
    assert headers["exos-request-id"] == "request-1"

    assert_received {:read, [%{"name" => "one"}, context]}
    assert %{request_id: "request-1", target: "host-1", generation: "7"} = context
    assert %{execution_id: nil, step_id: nil, policy: nil, restricted: []} = context
    refute_received {_, _}
  end

  test "reads leave the state directory as it was" do
    provider =
      provider(
        read: fn
          %{"name" => "refused"}, _ -> {:error, %{kind: "not_found", message: "none"}}
          %{"name" => "large"}, _ -> {:ok, %{"data" => String.duplicate("a", 60)}}
          %{"name" => "slow"}, _ -> Process.sleep(:infinity)
          _, _ -> {:ok, %{"data" => "stored"}}
        end
      )

    before = state(provider)
    assert Map.has_key?(before, "receipts.sqlite3")

    assert {200, _, _} = read_thing(provider)
    assert error(read_thing(provider, input("refused"))) == {422, "read_refused"}
    assert error(read_thing(provider, input("large"))) == {422, "result_too_large"}
    assert error(read_thing(provider, input("slow"), soon(100))) == {504, "deadline_exceeded"}
    assert error(read_thing(provider, input(1))) == {422, "invalid_input"}
    assert state(provider) == before

    # The comparison does see a receipt.
    assert {200, _, _} = submit(provider, admitted(provider))
    refute state(provider) == before
  end

  defp input(name), do: %{"input" => %{"name" => name}}

  test "a write sent as a read is refused before the provider is asked" do
    provider = provider()
    answer = read_thing(provider, %{"operation_id" => "thing_create"})
    assert error(answer) == {409, "plan_required"}
    refute_received {_, _}
  end

  test "a read-only operation has neither a plan nor a submission" do
    provider = provider()
    body = plan_body(%{"operation_id" => "thing_get"})
    answer = request(provider.socket, "POST", "/provider/plans", envelope(), body)
    assert error(answer) == {409, "read_only_operation"}
    refute_received {_, _}

    admitted = admitted(provider, %{"operation_id" => "thing_get"})
    assert_received {:prepare, _}
    assert error(submit(provider, admitted)) == {409, "read_only_operation"}
    refute_received {_, _}
    assert error(receipt(provider, Receipts.id("exec-1", "step-1"))) == {404, "not_found"}
  end

  for {name, overrides, expected} <- [
        {"another provider", %{"provider" => "other"}, {409, "binding_mismatch"}},
        {"another target", %{"target" => "host-2"}, {409, "binding_mismatch"}},
        {"another generation", %{"generation" => "8"}, {409, "binding_mismatch"}},
        {"an unknown operation", %{"operation_id" => "thing_list"}, {404, "unknown_operation"}},
        {"another contract version", %{"contract_version" => "1"}, {409, "unsupported_contract"}},
        {"input outside the contract", %{"input" => %{"name" => 1}}, {422, "invalid_input"}},
        {"a plan", %{"plan" => %{}}, {400, "invalid_request"}},
        {"a guard", %{"guard" => "guard"}, {400, "invalid_request"}},
        {"a step", %{"step_id" => "step-1"}, {400, "invalid_request"}}
      ] do
    test "a read with #{name} is refused before the provider is asked" do
      answer = read_thing(provider(), unquote(Macro.escape(overrides)))
      assert error(answer) == unquote(expected)
      refute_received {_, _}
    end
  end

  test "a result is refused whole when its JSON is larger than the operation declares" do
    # The contract declares 40 bytes, and `{"data":""}` has 11.
    provider = provider(read: fn %{"name" => data}, _ -> {:ok, %{"data" => data}} end)
    fits = String.duplicate("a", 29)
    assert {200, _, %{"result" => %{"data" => ^fits}}} = read_thing(provider, input(fits))

    # The second one has fewer characters than the limit, but more bytes.
    for data <- [fits <> "a", String.duplicate("é", 15)] do
      assert {422, _, %{"error" => error} = body} = read_thing(provider, input(data))
      assert %{"kind" => "result_too_large", "message" => message} = error
      assert {map_size(body), map_size(error)} == {1, 2}
      refute message =~ data
    end
  end

  test "the provider's own refusal is passed on" do
    refuse = fn _, _ -> {:error, %{kind: "not_found", message: "no such thing"}} end

    assert {422, _, %{"error" => %{"kind" => "read_refused", "refusal" => refusal}}} =
             read_thing(provider(read: refuse))

    assert refusal == %{"kind" => "not_found", "message" => "no such thing"}
  end

  for {name, answer} <- [
        {"a result outside the contract", {:ok, %{"data" => 1}}},
        {"a result that is not JSON", {:ok, %{"data" => {:a, :b}}}},
        {"text that is not UTF-8", {:ok, %{"data" => <<255>>}}},
        {"a refusal without a kind", {:error, :enoent}},
        {"an answer outside the behaviour", :ok}
      ] do
    @tag capture_log: true
    test "#{name} is not handed out" do
      provider = provider(read: fn _, _ -> unquote(Macro.escape(answer)) end)
      assert error(read_thing(provider)) == {500, "provider_failed"}
    end
  end

  test "a read is stopped at its deadline" do
    provider = provider(read: waiting(self()))
    assert error(read_thing(provider, %{}, soon(1_000))) == {504, "deadline_exceeded"}
    assert_received {:reader, reader}
    refute Process.alive?(reader)
  end

  test "nothing of a read is logged" do
    read = fn
      %{"name" => "private-crash"} = input, _ -> raise ArgumentError, "private #{input["name"]}"
      %{"name" => "private-large"}, _ -> {:ok, %{"data" => String.duplicate("private", 9)}}
      _, _ -> {:ok, %{"data" => "private-data"}}
    end

    log =
      capture_log(fn ->
        provider = provider(read: read)
        assert {200, _, _} = read_thing(provider, input("private-name"))
        assert error(read_thing(provider, input("private-large"))) == {422, "result_too_large"}
        assert error(read_thing(provider, input("private-crash"))) == {500, "provider_failed"}
      end)

    assert log =~ "ArgumentError"
    refute log =~ "private"
  end

  test "submissions run while reads use their whole limit" do
    provider = provider([read: waiting(self())], read_concurrency: 2, concurrency: 1)
    reads = for _ <- 1..2, do: Task.async(fn -> read_thing(provider) end)
    readers = for _ <- 1..2, do: assert_receive({:reader, _}, 2_000)
    assert error(read_thing(provider)) == {503, "busy"}

    assert {200, _, %{"receipt" => %{"stage" => "completed"}}} =
             submit(provider, admitted(provider))

    # The reads were still running, and their places are free again afterwards.
    for {:reader, reader} <- readers, do: send(reader, {:answer, "late"})
    assert [{200, _, _}, {200, _, _}] = Task.await_many(reads)
    eventually(fn -> Task.Supervisor.children(part(provider, Reads)) == [] end)
    again = Task.async(fn -> read_thing(provider) end)
    assert_receive {:reader, reader}, 2_000
    send(reader, {:answer, "again"})
    assert {200, _, %{"result" => %{"data" => "again"}}} = Task.await(again)
  end

  test "reads run while plans and submissions use their whole limit" do
    test = self()

    wait = fn input, _ ->
      send(test, {:planner, self()})
      receive(do: (:go -> {:ok, %{plan: input, digest: Digest.of(input), effects: %{}}}))
    end

    provider = provider([prepare: wait], concurrency: 1)

    plan =
      Task.async(fn ->
        request(provider.socket, "POST", "/provider/plans", envelope(), plan_body())
      end)

    assert_receive {:planner, planner}, 2_000
    assert {200, _, _} = read_thing(provider)
    send(planner, :go)
    assert {200, _, _} = Task.await(plan)
  end

  describe "a lost answer" do
    # Both times the very same bytes, so also the same deadline. It is far away, because
    # a provider that stops gives its open requests five seconds.
    defp bytes do
      body = Jason.encode!(plan_body(%{"operation_id" => "thing_get"}))

      headers = [
        {"content-length", byte_size(body)},
        {"connection", "close"} | envelope(soon(60_000))
      ]

      [head("POST", "/provider/reads", headers), body]
    end

    defp send_read(provider, bytes) do
      client = connect(provider.socket)
      :ok = :gen_tcp.send(client, bytes)
      client
    end

    test "after a closed connection is fetched by the same read" do
      provider = provider(read: waiting(self()))
      before = state(provider)
      bytes = bytes()
      lost = send_read(provider, bytes)
      assert_receive {:reader, _}, 2_000
      :gen_tcp.close(lost)

      client = send_read(provider, bytes)
      assert_receive {:reader, reader}, 2_000
      send(reader, {:answer, "second"})
      assert read_to_end(client) =~ ~s({"result":{"data":"second"}})
      assert state(provider) == before
    end

    test "leaves its read running, in its place, until that finishes" do
      provider = provider([read: waiting(self())], read_concurrency: 1)
      lost = send_read(provider, bytes())
      assert_receive {:reader, reader}, 2_000
      monitor = Process.monitor(reader)
      :gen_tcp.close(lost)
      # The provider has noticed that its caller is gone.
      eventually(fn ->
        :ranch.procs(part(provider, ExOS.Provider.Listener), :connections) == []
      end)

      assert error(read_thing(provider)) == {503, "busy"}
      refute_received {:DOWN, ^monitor, _, _, _}

      send(reader, {:answer, "unheard"})
      assert_receive {:DOWN, ^monitor, _, _, :normal}, 2_000
      eventually(fn -> Task.Supervisor.children(part(provider, Reads)) == [] end)
      client = send_read(provider, bytes())
      assert_receive {:reader, reader}, 2_000
      send(reader, {:answer, "next"})
      assert read_to_end(client) =~ ~s({"result":{"data":"next"}})
    end

    test "after a restart is fetched by the same read" do
      provider = provider(read: waiting(self()))
      bytes = bytes()
      lost = send_read(provider, bytes)
      assert_receive {:reader, reader}, 2_000
      :ok = stop_supervised(provider.name)
      refute Process.alive?(reader)
      assert read_to_end(lost) == ""

      provider = provider([], state_directory: provider.directory)
      assert read_to_end(send_read(provider, bytes)) =~ ~s({"result":{"data":"stored"}})
    end
  end
end
