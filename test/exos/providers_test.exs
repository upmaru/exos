defmodule ExOS.ProvidersTest do
  use ExUnit.Case, async: true

  alias ExOS.{ProviderFixture, Providers}

  @moduletag :capture_log
  @id "exos-test"
  @target "host-1"

  setup do
    {:ok, root: ProviderFixture.directory()}
  end

  defp start(root, opts \\ []) do
    name = Module.concat(__MODULE__, "P#{System.unique_integer([:positive])}")
    defaults = [name: name, directory: ProviderFixture.enabled(root), interval: 20, timeout: 500]
    start_supervised!({Providers, Keyword.merge(defaults, opts)}, id: name)
    name
  end

  defp operations(server, target \\ @target) do
    for binding <- Providers.bindings(server, target), id <- Map.keys(binding.contracts), do: id
  end

  defp wait_for(server, id, status) do
    Enum.find_value(1..250, fn _ ->
      if Providers.status(server)[id] == status, do: true, else: Process.sleep(20) && nil
    end) || flunk("#{id} is #{inspect(Providers.status(server)[id])}, not #{inspect(status)}")
  end

  # Waits until the running check has ended, whatever it found.
  defp checked(server) do
    Enum.find_value(1..250, fn _ ->
      if :sys.get_state(server).providers[@id].check, do: Process.sleep(20) && nil, else: true
    end) || flunk("the check of #{@id} did not end")
  end

  defp unavailable(server, target \\ @target) do
    for id <- ["thing_get", "thing_create"],
        do: assert({:error, :unavailable} = Providers.resolve(server, target, id))
  end

  test "a host without an enabled set has no providers", %{root: root} do
    assert Providers.status(start(root, directory: nil)) == %{}
    assert Providers.status(start(root)) == %{}
  end

  test "a verified provider's operations are active for its target only", %{root: root} do
    root |> ProviderFixture.enable(@id) |> ProviderFixture.run()
    server = start(root)
    wait_for(server, @id, :active)

    assert {:ok, binding, contract} = Providers.resolve(server, @target, "thing_get")
    assert {binding.provider, binding.target, binding.generation} == {@id, @target, "7"}
    assert contract.effects == :read_only
    assert {:ok, ^binding, _} = Providers.resolve(server, @target, "thing_create")
    assert {:error, :unavailable} = Providers.resolve(server, @target, "thing_other")
    unavailable(server, "host-2")
    assert Providers.bindings(server, "host-2") == []
  end

  test "further checks leave one binding", %{root: root} do
    entry = ProviderFixture.enable(root, @id)
    test = self()
    ProviderFixture.run(entry, fn manifest -> send(test, :checked) && manifest end)
    server = start(root)
    for _ <- 1..4, do: assert_receive(:checked, 2_000)
    wait_for(server, @id, :active)
    ProviderFixture.write(root, @id, entry)
    for _ <- 1..3, do: assert_receive(:checked, 2_000)
    assert [_] = Providers.bindings(server, @target)
  end

  test "a provider that starts late is found, and others do not wait for it", %{root: root} do
    late = ProviderFixture.enable(root, @id)

    root
    |> ProviderFixture.enable("exos-other", operations: [{"other_get", ProviderFixture.read()}])
    |> ProviderFixture.run()

    server = start(root)
    wait_for(server, "exos-other", :active)
    wait_for(server, @id, {:inactive, :not_sent})
    assert operations(server) == ["other_get"]
    unavailable(server)

    ProviderFixture.run(late)
    wait_for(server, @id, :active)
    assert Enum.sort(operations(server)) == ["other_get", "thing_create", "thing_get"]
  end

  test "a provider that stops loses all operations until it was verified again", %{root: root} do
    entry = ProviderFixture.enable(root, @id)
    running = ProviderFixture.run(entry)
    server = start(root)
    wait_for(server, @id, :active)
    {:ok, %{guard: before}, _} = Providers.resolve(server, @target, "thing_get")

    ProviderFixture.stop(entry, running)
    wait_for(server, @id, {:inactive, :not_sent})
    unavailable(server)

    ProviderFixture.run(entry)
    wait_for(server, @id, :active)
    {:ok, %{guard: guard}, _} = Providers.resolve(server, @target, "thing_get")
    assert guard != before
  end

  test "a running provider that differs from its files is not active", %{root: root} do
    for {change, reason} <- [
          {&Map.put(&1, "version", "1.2.4"), :binding_mismatch},
          {&Map.put(&1, "provider", "exos-other"), :binding_mismatch},
          {&Map.put(&1, "target", "host-2"), :binding_mismatch},
          {&Map.put(&1, "generation", "8"), :binding_mismatch},
          {&Map.update!(&1, "operations", fn [one | _] -> [one] end), :binding_mismatch},
          {&put_in(&1, ["cassette", "digest"], "other"), :binding_mismatch},
          {&Map.delete(&1, "guard"), :binding_mismatch},
          {&Map.put(&1, "more", 1), :binding_mismatch},
          {fn _ -> {400, %{"error" => %{"kind" => "unsupported_protocol", "message" => "m"}}} end,
           {:refused, "unsupported_protocol"}},
          {fn _ -> {200, []} end, :invalid_answer}
        ] do
      entry = ProviderFixture.enable(root, @id)
      running = ProviderFixture.run(entry, change)
      server = start(root)
      wait_for(server, @id, {:inactive, reason})
      unavailable(server)
      stop_supervised!(server)
      ProviderFixture.stop(entry, running)
    end
  end

  test "an active provider that changes its answer is withdrawn as a whole", %{root: root} do
    entry = ProviderFixture.enable(root, @id)
    generation = start_supervised!({Agent, fn -> "7" end})

    ProviderFixture.run(entry, &Map.put(&1, "generation", Agent.get(generation, fn g -> g end)))
    server = start(root)
    wait_for(server, @id, :active)
    Agent.update(generation, fn _ -> "8" end)
    wait_for(server, @id, {:inactive, :binding_mismatch})
    unavailable(server)
  end

  test "a hanging provider is withdrawn after the time limit", %{root: root} do
    entry = ProviderFixture.enable(root, @id)
    hang = start_supervised!({Agent, fn -> false end})

    ProviderFixture.run(entry, fn manifest ->
      if Agent.get(hang, & &1), do: Process.sleep(:infinity)
      manifest
    end)

    server = start(root, timeout: 100)
    wait_for(server, @id, :active)
    Agent.update(hang, fn _ -> true end)
    wait_for(server, @id, {:inactive, :no_answer})
    unavailable(server)
  end

  test "a disabled provider is withdrawn although it still runs", %{root: root} do
    root |> ProviderFixture.enable(@id) |> ProviderFixture.run()
    server = start(root)
    wait_for(server, @id, :active)
    ProviderFixture.disable(root, @id)
    wait_for(server, @id, nil)
    unavailable(server)
  end

  describe "a check that is still running" do
    setup %{root: root} do
      entry = ProviderFixture.enable(root, @id)
      test = self()

      ProviderFixture.run(entry, fn manifest ->
        send(test, {:asked, self()})

        receive do
          :answer -> manifest
        end
      end)

      {:ok, entry: entry}
    end

    # The interval is so long that only the check itself can notice the change.
    test "cannot activate a provider that was disabled meanwhile", %{root: root} do
      server = start(root, interval: 60_000, timeout: 5_000)
      assert_receive {:asked, provider}, 2_000
      ProviderFixture.disable(root, @id)
      send(provider, :answer)
      checked(server)
      assert Providers.status(server) == %{@id => {:inactive, :starting}}
      unavailable(server)
    end

    test "cannot activate the binding that a new entry replaced", %{root: root, entry: entry} do
      server = start(root, interval: 60_000, timeout: 5_000)
      assert_receive {:asked, provider}, 2_000
      ProviderFixture.write(root, @id, %{entry | "generation" => "8"})
      send(provider, :answer)
      checked(server)
      assert Providers.status(server) == %{@id => {:inactive, :starting}}
      unavailable(server)
    end

    test "waits for the package of a provider that was enabled meanwhile", %{root: root} do
      server = start(root, timeout: 5_000)
      assert_receive {:asked, provider}, 2_000
      many = [{"thing_get", %{}} | for(n <- 1..500, do: {"more_#{n}", %{}})]
      ProviderFixture.enable(root, "exos-other", operations: many)
      wait_for(server, "exos-other", {:inactive, :starting})
      send(provider, :answer)

      seen =
        Stream.repeatedly(fn -> Process.sleep(1) && Providers.status(server)[@id] end)
        |> Stream.take(5_000)
        |> Enum.take_while(&(&1 != {:inactive, :conflict}))

      assert length(seen) < 5_000
      refute :active in seen
    end

    test "is dropped when the next look at the set finds the change", %{root: root} do
      server = start(root, timeout: 5_000)
      assert_receive {:asked, provider}, 2_000
      ProviderFixture.disable(root, @id)
      wait_for(server, @id, nil)
      send(provider, :answer)
      Process.sleep(100)
      assert Providers.status(server) == %{}
      unavailable(server)
    end
  end

  test "a changed entry withdraws the old binding before the new one is verified", c do
    entry = ProviderFixture.enable(c.root, @id)
    ProviderFixture.run(entry)
    server = start(c.root)
    wait_for(server, @id, :active)
    # The provider still runs with the old target.
    ProviderFixture.write(c.root, @id, %{entry | "target" => "host-2"})
    wait_for(server, @id, {:inactive, :binding_mismatch})
    unavailable(server)
    unavailable(server, "host-2")
  end

  test "an unusable enabled set withdraws everything", %{root: root} do
    root |> ProviderFixture.enable(@id) |> ProviderFixture.run()
    server = start(root)
    wait_for(server, @id, :active)
    File.rename!(ProviderFixture.enabled(root), Path.join(root, "moved"))
    File.write!(ProviderFixture.enabled(root), "")
    wait_for(server, @id, nil)
    unavailable(server)
  end

  test "an invalid entry or package leaves other providers alone", %{root: root} do
    root |> ProviderFixture.enable(@id) |> ProviderFixture.run()
    ProviderFixture.write(root, "exos-broken", "{")

    root
    |> ProviderFixture.enable("exos-changed", operations: [{"changed", %{}}])
    |> ProviderFixture.repackage(&Map.put(&1, "version", "9"))

    routed = ProviderFixture.enable(root, "exos-routed")
    ProviderFixture.write(root, "exos-routed", %{routed | "manifest" => nil, "cassette" => nil})

    server = start(root)
    wait_for(server, @id, :active)
    wait_for(server, "exos-broken", {:inactive, :invalid_entry})
    wait_for(server, "exos-changed", {:inactive, :provider_mismatch})
    wait_for(server, "exos-routed", {:inactive, :no_operations})
    assert Enum.sort(operations(server)) == ["thing_create", "thing_get"]
  end

  describe "two enabled providers" do
    test "with one operation for the same target are both unavailable", %{root: root} do
      root |> ProviderFixture.enable(@id) |> ProviderFixture.run()
      server = start(root)
      wait_for(server, @id, :active)

      # The second one does not even run.
      ProviderFixture.enable(root, "exos-other", operations: [{"thing_get", %{}}, {"more", %{}}])
      wait_for(server, "exos-other", {:inactive, :conflict})
      wait_for(server, @id, {:inactive, :conflict})
      assert operations(server) == []

      ProviderFixture.disable(root, "exos-other")
      wait_for(server, @id, :active)
    end

    test "in conflict are never active, whichever package is read first", %{root: root} do
      test = self()
      # Many operations take longer to read than one.
      many = [{"thing_get", %{}} | for(n <- 1..150, do: {"more_#{n}", %{}})]

      for {id, operations} <- [{@id, [{"thing_get", %{}}]}, {"exos-other", many}] do
        root
        |> ProviderFixture.enable(id, operations: operations)
        |> ProviderFixture.run(fn manifest -> send(test, {:asked, id}) && manifest end)
      end

      server = start(root)
      wait_for(server, @id, {:inactive, :conflict})
      wait_for(server, "exos-other", {:inactive, :conflict})
      # A provider that nobody asks cannot have been active.
      refute_received {:asked, _}
    end

    test "with the same cassette for two targets do not affect each other", %{root: root} do
      for {id, target} <- [{@id, @target}, {"exos-other", "host-2"}] do
        root
        |> ProviderFixture.enable(id, cassette: "shared", entry: %{"target" => target})
        |> ProviderFixture.run()
      end

      server = start(root)
      wait_for(server, @id, :active)
      wait_for(server, "exos-other", :active)
      ProviderFixture.disable(root, @id)
      wait_for(server, @id, nil)
      unavailable(server)
      assert operations(server, "host-2") == ["thing_create", "thing_get"]
    end

    test "with other content under one cassette name are both unavailable", %{root: root} do
      for {id, target, operation} <- [{@id, @target, "one"}, {"exos-other", "host-2", "two"}] do
        options = [
          cassette: "shared",
          entry: %{"target" => target},
          operations: [{operation, %{}}]
        ]

        root |> ProviderFixture.enable(id, options) |> ProviderFixture.run()
      end

      server = start(root)
      wait_for(server, @id, {:inactive, :conflict})
      wait_for(server, "exos-other", {:inactive, :conflict})
      assert operations(server) ++ operations(server, "host-2") == []
    end
  end
end
