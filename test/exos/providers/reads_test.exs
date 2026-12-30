defmodule ExOS.Providers.ReadsTest do
  @moduledoc """
  Who may run a provider's read, and in which project. The provider only serves its
  manifest here: a decision never contacts it.
  """
  use ExOS.DataCase, async: false

  import ExOS.PolicyFixtures, only: [target: 0]

  alias ExOS.{Journal, PolicyFixtures, ProviderFixture, Providers}
  alias ExOS.Policy.Store
  alias ExOS.Providers.Reads

  @moduletag :capture_log
  @reads ["thing_get", "thing_list", "thing_count", "host_get"]
  @agent %{
    gateway: "macus",
    principal: "agent:claude",
    target: "exos-vz-1",
    scopes: ["thing.use"]
  }

  setup do
    root = ProviderFixture.directory()
    name = %{"type" => "string", "maxLength" => 16}
    project = %{"type" => "string", "maxLength" => 10}

    entry =
      ProviderFixture.enable(root, "exos-test",
        entry: %{"target" => target()},
        operations: [
          {"thing_get", read(%{"project" => project, "name" => name}, ["name"])},
          {"thing_list", read(%{"project" => project}, [])},
          {"thing_count", read(%{"project" => project, "name" => name}, ["project"])},
          {"host_get", read(%{"name" => name}, [])},
          {"site_get", site(%{"site" => name}, ["site"], "site")},
          {"site_list", site(%{"site" => name}, [], "site")},
          {"open_get", open(%{"site" => name}, "site")},
          {"open_list", open(%{}, nil)},
          {"thing_create", ProviderFixture.input(%{"project" => project}, [], "project")}
        ]
      )

    test = self()

    ProviderFixture.serve(entry["socket"], fn conn ->
      if conn.request_path != "/provider/manifest", do: send(test, {:contacted, conn})
      manifest = entry["manifest"] |> File.read!() |> Jason.decode!()
      binding = %{"target" => target(), "generation" => "7", "guard" => "guard"}
      {200, Map.merge(manifest, binding)}
    end)

    server =
      start_supervised!(
        {Providers, name: nil, directory: ProviderFixture.enabled(root), interval: 20}
      )

    until(fn -> Providers.status(server) == %{"exos-test" => :active} end)
    on_exit(fn -> refute_received {:contacted, _} end)
    {:ok, server: server, root: root}
  end

  defp read(properties, required),
    do: site(properties, required, if(properties["project"], do: "project"))

  defp site(properties, required, namespace) do
    Map.merge(ProviderFixture.read(), ProviderFixture.input(properties, required, namespace))
  end

  # Its schema accepts properties that it does not list.
  defp open(properties, namespace) do
    path = ["requestBody", "content", "application/json", "schema", "additionalProperties"]
    put_in(site(properties, [], namespace), path, true)
  end

  defp until(fun, attempts \\ 250) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("it did not happen")
      true -> Process.sleep(20) && until(fun, attempts - 1)
    end
  end

  # A grant that a read can use: it names no limits.
  defp grant(overrides \\ %{}) do
    PolicyFixtures.grant(Map.merge(%{"operations" => @reads, "limits" => %{}}, overrides))
  end

  defp policy(grants, revision \\ 1) do
    if revision == 1,
      do: start_supervised!({Store, mode: :standalone, issuer: "operator", target: target()})

    document = PolicyFixtures.fields("standalone", %{"grants" => grants, "revision" => revision})
    {:ok, :activated} = document |> Jason.encode!() |> Store.activate()
    :ok
  end

  defp named(grants), do: grants |> Enum.with_index(&Map.put(&1, "id", "grant-#{&2}"))

  defp prepare(server, id, input, caller \\ @agent),
    do: Reads.prepare(server, caller, id, "1", input)

  defp listed(server, caller \\ @agent),
    do: server |> Reads.list(caller) |> Enum.map(& &1.operation_id)

  # The refusal's code and the reason in the evidence, which never names a resource.
  defp refusal({:error, refusal}) do
    evidence = Jason.encode!(refusal.evidence)
    for name <- ["agents", "staging", "secret"], do: refute(evidence =~ name)
    {refusal.code, refusal.evidence["policy_reason"]}
  end

  test "the policy and the signed scope are enough", %{server: server} do
    policy([grant()])
    assert listed(server) == ["host_get", "thing_count", "thing_get", "thing_list"]
    input = %{"project" => "agents", "name" => "one"}
    assert {:ok, read} = prepare(server, "thing_get", input)
    assert %{input: ^input, chosen?: false, request: %{namespace: "agents"}} = read
    assert read.binding.provider == "exos-test"
    assert {:ok, %{"policy" => %{"revision" => 1}} = evidence} = Reads.admit(read, now())
    assert Map.keys(evidence) == ["policy"]
  end

  test "each missing part of the authority hides and refuses the read", %{server: server} do
    policy([grant(%{"operations" => ["thing_get"]})])
    assert listed(server) == ["thing_get"]
    input = %{"project" => "agents", "name" => "one"}

    for change <- [
          %{scopes: []},
          %{scopes: ["thing.other", "executions.read"]},
          %{principal: "agent:other"},
          %{target: "host-2"}
        ] do
      caller = Map.merge(@agent, change)
      assert listed(server, caller) == []
      # The provider serves one target only, so nothing is active on another one.
      code = if change[:target], do: :unknown, else: :unavailable
      assert {^code, _} = refusal(prepare(server, "thing_get", input, caller))
    end

    assert refusal(prepare(server, "thing_list", %{})) == {:unavailable, "operation_not_granted"}

    assert {:error, %{code: :unknown}} =
             Reads.prepare(server, @agent, "thing_get", "2", input)
  end

  test "an operation that needs a plan is never a read", %{server: server} do
    policy([grant(%{"operations" => ["thing_create"]})])
    assert {:ok, _, %{effects: :planned}} = Providers.resolve(server, target(), "thing_create")
    assert listed(server) == []

    assert prepare(server, "thing_create", %{"project" => "agents"}) ==
             {:error, %{code: :unknown, evidence: %{}}}
  end

  test "nothing is allowed without a policy, or without the provider", context do
    %{server: server, root: root} = context
    assert listed(server) == []
    assert {:unavailable, "policy_" <> _} = refusal(prepare(server, "thing_list", %{}))

    policy([grant()])
    {:ok, _} = prepare(server, "thing_list", %{})
    ProviderFixture.disable(root, "exos-test")
    until(fn -> Providers.status(server) == %{} end)
    assert listed(server) == []
    assert {:unknown, nil} = refusal(prepare(server, "thing_list", %{}))

    stop_supervised!(Providers)
    assert listed(server) == []
    assert {:unknown, nil} = refusal(prepare(server, "thing_list", %{}))
  end

  test "an input that does not fit is refused only for a caller with authority", context do
    %{server: server} = context
    policy([grant()])

    for input <- [
          nil,
          "agents",
          %{},
          %{"name" => 1},
          %{"name" => 1, "project" => "agents"},
          %{"name" => "one", "secret" => 1},
          %{"name" => "one", "project" => ""},
          %{"name" => "one", "project" => nil}
        ] do
      assert refusal(prepare(server, "thing_get", input)) == {:invalid_input, nil}
      stranger = %{@agent | principal: "agent:other"}

      assert refusal(prepare(server, "thing_get", input, stranger)) ==
               {:unavailable, "operation_not_granted"}
    end
  end

  test "a project outside the policy is refused without saying which exist", context do
    %{server: server} = context
    policy([grant()])
    refused = prepare(server, "thing_get", %{"project" => "staging", "name" => "one"})
    assert refusal(refused) == {:unavailable, "not_granted"}
    {:error, refusal} = refused
    assert Map.keys(refusal) == [:code, :evidence]
  end

  describe "without a project in the input" do
    test "the only allowed one is filled in", %{server: server} do
      policy([grant()])
      assert {:ok, read} = prepare(server, "thing_list", %{})
      assert %{input: %{"project" => "agents"}, chosen?: true} = read
      assert read.request.namespace == "agents"
      assert {:ok, _} = Reads.admit(read, now())
    end

    test "a contract that requires one gets it before the input is checked", context do
      %{server: server} = context
      policy([grant()])
      assert {:ok, read} = prepare(server, "thing_count", %{"name" => "one"})
      assert %{input: %{"project" => "agents", "name" => "one"}, chosen?: true} = read
      assert refusal(prepare(server, "thing_count", %{"name" => 1})) == {:invalid_input, nil}

      policy([grant(%{"namespaces" => ["agents", "staging"]})], 2)
      assert {:error, %{projects: ["agents", "staging"]}} = prepare(server, "thing_count", %{})
    end

    test "several are named to the caller, in byte order and only once", %{server: server} do
      policy(named([grant(%{"namespaces" => ["staging", "agents"]}), grant()]))
      result = prepare(server, "thing_list", %{})
      assert {:error, %{projects: ["agents", "staging"], more: false}} = result
      assert refusal(result) == {:project_required, "project_required"}
    end

    test "at most 32 are named", %{server: server} do
      names = for n <- 10..42, do: "p#{n}"
      policy([grant(%{"namespaces" => Enum.reverse(names)})])
      assert {:error, %{projects: projects, more: true}} = prepare(server, "thing_list", %{})
      assert projects == Enum.take(names, 32)

      policy([grant(%{"namespaces" => Enum.drop(names, 1)})], 2)
      assert {:error, %{projects: projects, more: false}} = prepare(server, "thing_list", %{})
      assert projects == Enum.drop(names, 1)
    end

    test "projects of other callers and operations, or with conditions, are left out", context do
      %{server: server} = context

      policy(
        named([
          grant(),
          grant(%{"namespaces" => ["other"], "principals" => ["agent:other"]}),
          grant(%{"namespaces" => ["foreign"], "operations" => ["thing_get"]}),
          grant(%{"namespaces" => ["asked"], "approval" => "always"}),
          grant(%{"namespaces" => ["capped"], "limits" => %{"cpu" => 1}})
        ])
      )

      assert {:ok, %{request: %{namespace: "agents"}}} = prepare(server, "thing_list", %{})

      for {project, reason} <- [{"asked", "approval_required"}, {"capped", "not_granted"}] do
        refused = prepare(server, "thing_list", %{"project" => project})
        assert refusal(refused) == {:unavailable, reason}
      end
    end

    test "a policy that names no usable project hides the read", %{server: server} do
      grants = [
        {%{"namespaces" => []}, "not_granted"},
        {%{"approval" => "always"}, "approval_required"},
        {%{"limits" => %{"cpu" => 1}}, "not_granted"}
      ]

      for {{overrides, reason}, revision} <- Enum.with_index(grants, 1) do
        policy([grant(overrides)], revision)
        refute "thing_list" in listed(server)
        assert refusal(prepare(server, "thing_list", %{})) == {:unavailable, reason}
      end
    end

    test "a project that the contract does not accept is not filled in", %{server: server} do
      policy([grant(%{"namespaces" => ["longer-than-ten"]})])
      assert refusal(prepare(server, "thing_list", %{})) == {:invalid_input, nil}
    end

    test "a contract without a project needs only the grant", %{server: server} do
      policy([grant(%{"namespaces" => []})])
      assert listed(server) == ["host_get"]
      assert {:ok, read} = prepare(server, "host_get", %{"name" => "one"})
      assert %{input: %{"name" => "one"}, chosen?: false, request: %{namespace: nil}} = read
      assert {:ok, _} = Reads.admit(read, now())
    end
  end

  describe "a contract that calls its namespace `site`" do
    @sites ["site_get", "site_list"]

    test "is limited to the sites in the grant, at the submission and at admission", c do
      %{server: server} = c
      policy([grant(%{"operations" => @sites, "namespaces" => ["north"]})])
      assert listed(server) == @sites

      assert {:ok, read} = prepare(server, "site_get", %{"site" => "north"})
      assert %{input: %{"site" => "north"}, request: %{namespace: "north"}} = read
      assert {:ok, _} = Reads.admit(read, now())
      refused = prepare(server, "site_get", %{"site" => "south"})
      assert refusal(refused) == {:unavailable, "not_granted"}

      policy([grant(%{"operations" => @sites, "namespaces" => ["south"]})], 2)
      assert refusal(Reads.admit(read, now())) == {:unavailable, "not_granted"}
      assert {:ok, _} = prepare(server, "site_get", %{"site" => "south"})
    end

    test "gets the only one filled in, and several named", %{server: server} do
      policy([grant(%{"operations" => @sites, "namespaces" => ["north"]})])
      assert {:ok, read} = prepare(server, "site_list", %{})
      assert %{input: %{"site" => "north"}, chosen?: true} = read
      refute is_map_key(read.input, "project")

      policy([grant(%{"operations" => @sites, "namespaces" => ["north", "south"]})], 2)
      result = prepare(server, "site_list", %{})
      assert {:error, %{projects: ["north", "south"], more: false}} = result
      assert refusal(Reads.admit(read, now())) == {:project_required, "project_required"}
    end
  end

  test "an input `project` that the contract does not declare never passes unseen", context do
    %{server: server} = context
    policy([grant(%{"operations" => ["open_get", "open_list"]})])
    assert {:ok, _} = prepare(server, "open_get", %{"site" => "agents", "more" => 1})
    assert {:ok, _} = prepare(server, "open_list", %{"more" => 1})

    for {id, input} <- [{"open_get", %{"site" => "agents"}}, {"open_list", %{}}],
        project <- ["agents", "staging", nil] do
      result = prepare(server, id, Map.put(input, "project", project))
      assert refusal(result) == {:invalid_input, nil}
    end
  end

  test "a name that no policy can list is not a namespace", %{server: server} do
    policy([grant(%{"operations" => ["site_get"]})])

    for name <- ["-", "-a", ".a", "a/b", "a:b", "a b", "a\n", 1, nil],
        do:
          assert(refusal(prepare(server, "site_get", %{"site" => name})) == {:invalid_input, nil})
  end

  test "admission decides again under the policy in force", %{server: server} do
    policy([grant()])
    {:ok, chosen} = prepare(server, "thing_list", %{})
    {:ok, given} = prepare(server, "thing_list", %{"project" => "agents"})

    # Another project beside the first: a given one still counts, a chosen one does not.
    policy([grant(%{"namespaces" => ["agents", "staging"]})], 2)
    assert {:ok, %{"policy" => %{"revision" => 2}}} = Reads.admit(given, now())
    assert {:error, %{projects: ["agents", "staging"]}} = Reads.admit(chosen, now())

    policy([grant(%{"namespaces" => ["staging"]})], 3)
    assert refusal(Reads.admit(given, now())) == {:unavailable, "not_granted"}
    assert refusal(Reads.admit(chosen, now())) == {:unavailable, "project_changed"}

    policy([], 4)

    for read <- [given, chosen],
        do: assert(refusal(Reads.admit(read, now())) == {:unavailable, "operation_not_granted"})
  end

  test "admission works inside the journal transaction", %{server: server} do
    policy([grant()])
    {:ok, read} = prepare(server, "thing_list", %{})
    assert {:ok, %{"policy" => _}} = Journal.Writer.run(fn -> Reads.admit(read, now()) end)
  end

  test "the digest does not depend on the order of keys, but on the nonce" do
    wide = Map.new(1..40, &{"key#{&1}", %{"b" => &1, "a" => [%{"d" => 1, "c" => nil}]}})
    copy = wide |> Jason.encode!() |> Jason.decode!()
    assert Reads.fingerprint("one", wide) == Reads.fingerprint("one", copy)
    %{"length" => length, "sha256" => digest} = Reads.fingerprint("one", wide)
    assert length == byte_size(Jason.encode!(wide))
    assert %{"length" => ^length, "sha256" => other} = Reads.fingerprint("two", wide)
    assert digest != other
  end
end
