defmodule ExOS.ScriptedProvider do
  @moduledoc """
  A provider with a create, as a script. It keeps receipts like the provider kit does and
  creates nothing. Each contact arrives at the test as `{:planned, body}`,
  `{:submitted, body, headers}`, `{:asked, receipt_id}`, `{:usage, body}` or `{:read, body}`.
  """
  import ExOS.DataCase, only: [between_queries: 1]
  import ExOS.GatewayFixtures, only: [host_id: 0]
  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias ExOS.Executions.{Execution, Follower}
  alias ExOS.{PolicyFixtures, ProviderFixture, Providers, Repo}
  alias ExOS.Providers.Writes

  @operation "incus_instance_create"
  @native "01234567-89ab-cdef-0123-456789abcdef"
  @digest "sha256:" <> String.duplicate("5", 64)

  def operation, do: @operation
  def native, do: @native
  def plan_digest, do: @digest

  @doc "Takes the place of ExOS's registry of providers and of its follower, which have none here."
  def enable(root) do
    for child <- [Follower, Providers] do
      :ok = Supervisor.terminate_child(ExOS.Supervisor, child)
    end

    on_exit(fn ->
      for child <- [Providers, Follower] do
        {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, child)
      end
    end)

    options = [directory: ProviderFixture.enabled(root), interval: 20]
    start_supervised!({Providers, options})
    start_supervised!({Follower, options})
    active()
  end

  def active, do: until(fn -> Providers.status() == %{"exos-incus" => :active} end)
  def inactive, do: until(fn -> Providers.status()["exos-incus"] != :active end)

  @doc "Starts ExOS's follower again, or leaves it stopped."
  def stop_follower, do: :ok = between_queries(fn -> stop_supervised(Follower) end)

  def start_follower(root, options \\ []) do
    options = Keyword.merge([directory: ProviderFixture.enabled(root), interval: 20], options)
    start_supervised!({Follower, options})
  end

  @doc "Leaves the providers active as they are, whatever happens to them."
  def stop_checking(root) do
    :ok = stop_supervised(Providers)
    start_supervised!({Providers, directory: ProviderFixture.enabled(root), interval: 600_000})
    active()
  end

  def until(fun, attempts \\ 500) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("it did not happen")
      true -> Process.sleep(10) && until(fun, attempts - 1)
    end
  end

  @doc "Waits until the execution is in `state`, and with `native` until that is known."
  def reaches(id, state, native \\ nil) do
    until(fn ->
      %{current_state: current, native_operation_id: known} = Repo.get!(Execution, id)
      current == state and (native == nil or known == native)
    end)
  end

  @doc "Starts and enables one. `opts` go to `ExOS.ProviderFixture.enable/3`."
  def scripted(opts \\ []) do
    root = ProviderFixture.directory()
    test = self()

    {:ok, script} =
      start_supervised(
        {Agent,
         fn ->
           %{
             test: test,
             guard: "guard-1",
             receipts: %{},
             effects: effects(),
             plan: & &1,
             refusal: nil,
             submit: fn receipt -> {200, %{"receipt" => receipt}} end
           }
         end}
      )

    options = [entry: %{"target" => host_id()}, operations: operations()]
    entry = ProviderFixture.enable(root, "exos-incus", Keyword.merge(options, opts))
    provider = %{root: root, script: script, entry: entry}
    server = serve(provider)
    enable(root)
    Map.put(provider, :server, server)
  end

  @doc "Listens again after `ExOS.ProviderFixture.stop/2`. A new start has a new guard."
  def serve(%{script: script, entry: entry}) do
    ProviderFixture.serve(entry["socket"], fn conn ->
      answer(conn, Agent.get(script, & &1), script, entry)
    end)
  end

  def script(%{script: script}, key, value), do: Agent.update(script, &Map.put(&1, key, value))

  @doc "Changes the receipt of a step, as the provider's own follower does."
  def progress(%{script: script}, id, changes) do
    Agent.update(script, fn state ->
      update_in(state.receipts[Writes.receipt_id(id, "create")], &Map.merge(&1, changes))
    end)
  end

  def forget(provider), do: script(provider, :receipts, %{})

  def accepted, do: %{"stage" => "accepted", "native_ref" => reference()}

  def completed(status \\ "completed") do
    result = %{"status" => status, "operation" => %{"note" => "marked-result"}}
    Map.merge(accepted(), %{"stage" => "completed", "result" => result})
  end

  def reference, do: %{"operation_id" => @native, "project" => "agents"}

  @doc "What the script resolves a create to. It fits the grant."
  def effects do
    %{
      "project" => "agents",
      "image" => %{"remote" => "local", "fingerprint" => PolicyFixtures.fingerprint()},
      "instance_type" => "container",
      "profiles" => ["default"],
      "networks" => ["agents0"],
      "config" => [%{"key" => "limits.cpu", "restricted" => false}],
      "devices" => [
        %{"name" => "root", "type" => "disk", "host_path" => nil, "restricted" => false}
      ],
      "limits" => %{"cpu" => 2, "memory_bytes" => 1_073_741_824}
    }
  end

  @doc "The create alone."
  def operations do
    text = %{"type" => "string", "minLength" => 1, "maxLength" => 63}
    properties = %{"project" => text, "name" => text}
    # Like the real contract, this one does not require the project.
    schema = %{
      "type" => "object",
      "properties" => properties,
      "required" => ["name"],
      "additionalProperties" => false
    }

    content = %{"application/json" => %{"schema" => schema}}

    [
      {@operation,
       %{
         "requestBody" => %{"required" => true, "content" => content},
         "description" => "Create an instance.",
         "x-exos-namespace" => "project",
         "x-tama-scopes" => ["incus.write"]
       }}
    ]
  end

  defp answer(%{request_path: "/provider/manifest"}, state, _, entry) do
    manifest = entry["manifest"] |> File.read!() |> Jason.decode!()
    live = %{"target" => host_id(), "generation" => "7", "guard" => state.guard}
    {200, Map.merge(manifest, live)}
  end

  defp answer(%{request_path: "/provider/plans"} = conn, state, _, _) do
    {:ok, bytes, _} = Plug.Conn.read_body(conn)
    %{"input" => input} = body = Jason.decode!(bytes)
    send(state.test, {:planned, body})

    state.plan.(
      {200,
       %{
         "plan" => %{"marked-plan" => input["name"]},
         "digest" => @digest,
         "effects" => state.effects,
         "guard" => state.guard,
         "preview" => preview(input, state.effects)
       }}
    )
  end

  defp answer(%{method: "POST", request_path: "/provider/usage"} = conn, state, _, _) do
    {:ok, bytes, _} = Plug.Conn.read_body(conn)
    send(state.test, {:usage, Jason.decode!(bytes)})

    if is_function(state.usage, 1),
      do: state.usage.(Map.new(conn.req_headers)),
      else: state.usage.()
  end

  defp answer(%{request_path: "/provider/reads"} = conn, state, _, _) do
    {:ok, bytes, _} = Plug.Conn.read_body(conn)
    send(state.test, {:read, Jason.decode!(bytes)})
    {200, %{"result" => %{"item" => "marked-item"}}}
  end

  # Only the first submission of a step claims it. A refusal leaves no receipt, because
  # nothing was started. After any other answer of `submit` the receipt says what was.
  defp answer(%{request_path: "/provider/submissions"} = conn, state, script, _) do
    {:ok, bytes, _} = Plug.Conn.read_body(conn)
    body = Jason.decode!(bytes)
    send(state.test, {:submitted, body, conn.req_headers})
    id = Writes.receipt_id(body["execution_id"], body["step_id"])

    cond do
      state.refusal ->
        state.refusal

      body["guard"] != state.guard ->
        error(409, "guard_mismatch")

      true ->
        receipt = Map.merge(receipt(id, body), accepted())
        Agent.update(script, &put_in(&1.receipts[id], receipt))
        state.submit.(receipt)
    end
  end

  defp answer(%{request_path: "/provider/receipts/" <> id}, state, _, _) do
    send(state.test, {:asked, id})

    case state.receipts do
      %{^id => receipt} -> {200, %{"receipt" => receipt}}
      _ -> error(404, "not_found")
    end
  end

  def error(status, kind), do: {status, %{"error" => %{"kind" => kind, "message" => "marked"}}}

  defp receipt(id, body) do
    body
    |> Map.take(~w(execution_id step_id target generation operation_id contract_version))
    |> Map.merge(%{
      "id" => id,
      "plan_digest" => @digest,
      "stage" => "claimed",
      "native_ref" => nil,
      "result" => nil,
      "error" => nil,
      "claimed_at" => 1,
      "updated_at" => 1
    })
  end

  defp preview(input, effects) do
    config = for %{"key" => key} <- effects["config"], into: %{}, do: {key, "1"}
    devices = for %{"name" => n, "type" => t} <- effects["devices"], do: {n, %{"type" => t}}
    marked = fn list, name -> for(%{"restricted" => true} = s <- list, do: s[name]) end

    %{
      "project" => effects["project"],
      "name" => input["name"],
      "config" => config,
      "devices" => Map.new(devices),
      "restricted" => %{
        "config" => marked.(effects["config"], "key"),
        "devices" => marked.(effects["devices"], "name")
      },
      "omitted" => %{"config" => [], "devices" => %{}}
    }
  end
end
