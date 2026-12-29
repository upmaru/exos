defmodule ExOS.Incus.ReadTest do
  use ExUnit.Case, async: true
  import ExOS.Incus.Fixture
  import ExUnit.CaptureLog
  alias ExOS.Incus.ScriptedIncus, as: Incus

  @project %{"project" => "agents"}
  @web Map.put(@project, "name", "web")
  @reads [{"list", @project}, {"get", @web}, {"state_get", @web}]

  # A value that must not leave the provider.
  @secret "marked-secret"

  defp item(incus, operation \\ "get") do
    assert {200, _, %{"result" => result}} =
             read(provider(incus), operation, input_for(operation))

    if operation == "list", do: hd(result["items"]), else: result["item"]
  end

  defp input_for("list"), do: @project
  defp input_for(_), do: @web

  defp with_instance(changes), do: Incus.start(%{instances: [Incus.instance("web", changes)]})

  defp refusal({422, _, %{"error" => %{"kind" => "read_refused", "refusal" => refusal}}}),
    do: refusal

  test "a list has the instances of the project in Incus's order" do
    incus = Incus.start()
    provider = provider(incus)
    assert {200, _, %{"result" => result}} = read(provider, "list", @project)
    assert %{"count" => 2, "truncated" => false, "items" => [web, db]} = result
    assert {"web", "db"} = {web["name"], db["name"]}

    # All but the configuration is as Incus says.
    parts = ~w(config devices expanded_config expanded_devices)
    assert web |> Map.drop(["omitted" | parts]) == Map.drop(Incus.instance("web"), parts)

    machines = Map.put(@project, "type", "virtual-machine")
    assert {200, _, %{"result" => %{"items" => [^db]}}} = read(provider, "list", machines)

    assert [%{"project" => "agents"}, %{"project" => "agents"}] =
             for({_, "/1.0/instances", query, _} <- Incus.requests(incus), do: query)

    assert Incus.writes(incus) == []
  end

  test "an instance and its state come from the project, without an ETag" do
    incus = Incus.start()
    provider = provider(incus)
    assert {200, _, %{"result" => result} = answer} = read(provider, "get", @web)
    assert %{"item" => %{"name" => "web", "omitted" => omitted}} = result
    assert {Map.keys(result), omitted} == {["item"], %{}}
    refute inspect(answer) =~ "native-etag"

    assert {200, _, %{"result" => %{"item" => state}}} = read(provider, "state_get", @web)
    assert state == Incus.default([:instance_state])

    assert [{"/1.0/instances/web", "agents"}, {"/1.0/instances/web/state", "agents"}] =
             for(
               {_, "/1.0/instances" <> _ = path, query, _} <- Incus.requests(incus),
               do: {path, query["project"]}
             )

    assert Incus.writes(incus) == []
  end

  # The lists are written out, so that a change of the provider's lists fails here.
  test "only the values that the specification lists are returned" do
    config =
      ~w(boot.autostart image.os limits.cpu security.nesting) ++
        ~w(cloud-init.user-data environment.DB_PASSWORD user.token volatile.eth0.hwaddr
           raw.lxc nvidia.runtime oci.entrypoint limit limits securityx.key new.key)

    device =
      ~w(type name path pool size readonly network nictype parent hwaddr ipv4.address
         ipv6.address listen connect) ++ ~w(source environment.key vlan new.option)

    {shown_config, omitted_config} = Enum.split(config, 4)
    {shown_device, omitted_device} = Enum.split(device, 14)

    values = fn shown, omitted ->
      Map.merge(Map.new(shown, &{&1, "ok-" <> &1}), Map.new(omitted, &{&1, @secret}))
    end

    for {own, other} <- [{"", "expanded_"}, {"expanded_", ""}], operation <- ["get", "list"] do
      item =
        %{
          (own <> "config") => values.(shown_config, omitted_config),
          (own <> "devices") => %{"data" => values.(shown_device, omitted_device)},
          (other <> "config") => %{},
          (other <> "devices") => %{"root" => %{"type" => "disk"}}
        }
        |> with_instance()
        |> item(operation)

      assert item[own <> "config"] == values.(shown_config, [])
      assert item[own <> "devices"] == %{"data" => values.(shown_device, [])}

      assert item["omitted"] == %{
               (own <> "config") => Enum.sort(omitted_config),
               (own <> "devices") => %{"data" => Enum.sort(omitted_device)}
             }

      refute inspect(item, limit: :infinity) =~ @secret
    end
  end

  test "a field that a later Incus adds is named only" do
    changes = %{"snapshots" => [%{"config" => %{"user.token" => @secret}}], "new" => @secret}

    for operation <- ["get", "list"] do
      item = changes |> with_instance() |> item(operation)
      assert %{"fields" => fields} = item["omitted"]
      assert Enum.sort(fields) == ["new", "snapshots"]
      refute inspect(item, limit: :infinity) =~ @secret
    end
  end

  test "an instance without configuration is read" do
    parts = ~w(config devices expanded_config expanded_devices)
    item = parts |> Map.new(&{&1, nil}) |> with_instance() |> item()
    assert Map.take(item, parts) == Map.new(parts, &{&1, %{}})
    assert item["omitted"] == %{}
  end

  test "a list is cut at the limit, and says so" do
    many = for number <- 1..130, do: Incus.instance("web-#{number}")
    incus = Incus.start(%{instances: many})
    provider = provider(incus)

    for {input, size} <- [{%{}, 100}, {%{"limit" => 3}, 3}, {%{"limit" => 130}, 130}] do
      assert {200, _, %{"result" => result}} = read(provider, "list", Map.merge(@project, input))
      assert Enum.map(result["items"], & &1["name"]) == for(n <- 1..size, do: "web-#{n}")
      assert {result["count"], result["truncated"]} == {130, size < 130}
    end

    assert Incus.writes(incus) == []
  end

  test "a list is cut at 256 KiB after the values are left out, and says so" do
    big = &Incus.instance("web-#{&1}", %{"description" => String.duplicate("d", 9_000)})
    incus = Incus.start(%{instances: Enum.map(1..60, big)})
    provider = provider(incus)
    assert {200, _, %{"result" => result}} = read(provider, "list", @project)
    size = byte_size(Jason.encode!(result))
    kept = length(result["items"])

    # Another instance would not have fitted.
    assert size <= 262_144 and size + 9_000 > 262_144
    assert Enum.map(result["items"], & &1["name"]) == for(n <- 1..kept, do: "web-#{n}")
    assert {result["count"], result["truncated"]} == {60, true}

    # Values that are left out do not count.
    secret = %{"config" => %{"user.data" => String.duplicate("s", 9_000)}}
    Incus.change(incus, [:instances], for(n <- 1..60, do: Incus.instance("web-#{n}", secret)))
    assert {200, _, %{"result" => result}} = read(provider, "list", @project)
    assert {length(result["items"]), result["truncated"]} == {60, false}
  end

  test "the size limit is met to the byte" do
    incus = Incus.start(%{instances: []})
    provider = provider(incus)
    list = fn sizes -> for n <- sizes, do: Incus.instance("web", %{"description" => d(n)}) end

    Incus.change(incus, [:instances], list.([100_000, 0]))
    assert {200, _, %{"result" => result}} = read(provider, "list", @project)
    free = 262_144 - byte_size(Jason.encode!(result))

    for {extra, status, kept} <- [{0, false, 2}, {1, true, 1}] do
      Incus.change(incus, [:instances], list.([100_000, free + extra]))
      assert {200, _, %{"result" => result}} = read(provider, "list", @project)
      assert {result["truncated"], length(result["items"])} == {status, kept}
    end
  end

  defp d(size), do: String.duplicate("d", size)

  test "one instance that is too large is refused without any of it" do
    incus = with_instance(%{"description" => d(262_144)})
    provider = provider(incus)

    for {operation, input} <- [{"list", @project}, {"get", @web}] do
      assert {422, _, %{"error" => error} = answer} = read(provider, operation, input)
      assert error["kind"] == "result_too_large"
      refute inspect(answer) =~ "dddd"
    end
  end

  # The client accepts 8 MiB. This is no outage, so it must not look like one.
  test "a project that is too large to list has a refusal of its own" do
    big = %{"config" => %{"user.data" => d(9_000)}}
    incus = Incus.start(%{instances: for(n <- 1..1_000, do: Incus.instance("web-#{n}", big))})
    answer = read(provider(incus), "list", Map.put(@project, "limit", 1))
    assert %{"kind" => "native_too_large"} = refusal(answer)
  end

  test "a name that changes the path is not asked for" do
    incus = Incus.start()
    provider = provider(incus)

    for operation <- ["get", "state_get"], name <- [".", ".."] do
      answer = read(provider, operation, %{@web | "name" => name})
      assert %{"kind" => "not_found"} = refusal(answer)
    end

    refute Enum.any?(Incus.requests(incus), &(elem(&1, 1) =~ "/instances"))
  end

  for {operation, input} <- @reads do
    test "#{operation} without a project is refused before Incus is asked" do
      incus = Incus.start()
      input = Map.delete(unquote(Macro.escape(input)), "project")
      answer = read(provider(incus), unquote(operation), input)
      assert %{"kind" => "project_required"} = refusal(answer)
      assert Incus.requests(incus) == []
    end

    test "#{operation} needs Incus" do
      incus = Incus.start()
      Incus.name(incus, %{"url" => "https://localhost:1"})
      provider = provider(incus)
      answer = read(provider, unquote(operation), unquote(Macro.escape(input)))
      assert %{"kind" => "incus_unavailable"} = refusal(answer)
      assert Incus.requests(incus) == []
    end

    test "#{operation} does not repeat an error of Incus" do
      incus = Incus.start(%{instances: Incus.refusal(500, @secret)})
      answer = read(provider(incus), unquote(operation), unquote(Macro.escape(input)))

      assert refusal(answer) == %{
               "kind" => "native",
               "message" => "Incus answered with status 500"
             }

      assert Incus.writes(incus) == []
    end
  end

  test "an instance that does not exist is not found" do
    incus = Incus.start()
    provider = provider(incus)

    for operation <- ["get", "state_get"] do
      answer = read(provider, operation, %{@web | "name" => "gone"})
      assert %{"kind" => "not_found"} = refusal(answer)
    end

    assert Incus.writes(incus) == []
  end

  test "a create is no read, and a read is no plan" do
    incus = Incus.start()
    provider = provider(incus)
    assert {409, _, %{"error" => create}} = read(provider, "create", input())
    assert create["kind"] == "plan_required"

    for {operation, input} <- @reads do
      name = %{"operation_id" => "incus_instance_" <> operation}
      assert {409, _, %{"error" => error}} = plan(provider, input, name)
      assert error["kind"] == "read_only_operation"
    end

    assert Incus.requests(incus) == []
  end

  test "a read leaves nothing in the log" do
    log =
      capture_log(fn ->
        incus = with_instance(%{"config" => %{"user.token" => @secret}, "description" => @secret})
        provider = provider(incus)

        for {operation, input} <- @reads,
            do: assert({200, _, _} = read(provider, operation, input))

        read(provider, "get", %{@web | "name" => "marked-name"})
      end)

    refute log =~ @secret
    refute log =~ "marked-name"
  end
end
