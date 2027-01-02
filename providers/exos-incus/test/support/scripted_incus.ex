defmodule ExOS.Incus.ScriptedIncus do
  @moduledoc """
  An Incus that only answers. It listens on HTTPS and demands a client certificate, as
  the real one does, and records every request. Nothing is ever created.

  Its state can be changed while a test runs. `:create` answers a create: a function of
  the request's body that returns `{status, body}` or `:hang_up`. `:before` is called with
  each request before it is answered, so that a test can change the state at that point.

  A restricted certificate without a project gets the answers of Incus 7.0.2, as read in
  its source and seen in `nix/tests/incus-access.nix`. The project itself, an instance and
  a create there are refused with 403 (`CheckPermission` in
  `internal/server/auth/driver_tls.go`, which `allowPermission` in `cmd/incusd/daemon.go`
  calls before anything else happens). A list of its instances is empty
  (`cmd/incusd/instances_get.go`). To wait for an operation there is refused with 403 too
  (`operationWaitGet` in `cmd/incusd/operations.go`), as long as Incus knows the operation.
  That is checked when the request arrives, so one that waits already gets its answer.

  The names of the projects and the instances of all projects are only those that the
  certificate covers (`projectsGet` in `cmd/incusd/api_project.go` and `instancesGet`). The
  resources of the machine and of a storage pool are open to a restricted certificate too
  (`cmd/incusd/resources.go` and `EntitlementCanViewResources` in `driver_tls.go`), and
  ignore the project. The list of the pools leaves out those that the project of the request
  may not use, and that is `default` if it names none (`storagePoolsGet` in
  `cmd/incusd/storage_pools.go` and `StoragePoolAllowed` in
  `internal/server/project/project.go`). These are read in the source of Incus 7.0.1 and
  7.5.1 and not tried. `:pool_lists` has other answers to that list, by the project.
  """
  @behaviour Plug
  import Plug.Conn
  alias ExOS.Kit.Fixture

  @operation "01234567-89ab-cdef-0123-456789abcdef"
  @image String.duplicate("a", 63) <> "1"
  @other_image String.duplicate("a", 63) <> "2"

  def operation, do: @operation
  def image, do: @image
  def other_image, do: @other_image

  @doc "Starts one. Returns its state and the environment of a provider that uses it."
  def start(changes \\ %{}),
    do: start(changes, Fixture.directory(), &ExUnit.Callbacks.start_supervised!/1)

  @doc "The same outside a test. `start_child` starts a child specification."
  def start(changes, directory, start_child) do
    tls = identities(directory)
    state = Map.merge(state(), changes)
    {:ok, agent} = Agent.start_link(fn -> Map.put(state, :requests, []) end)
    ref = make_ref()

    server =
      {Plug.Cowboy,
       scheme: :https,
       plug: {__MODULE__, agent},
       options:
         [ref: ref, port: 0, ip: {127, 0, 0, 1}, verify: :verify_peer] ++
           [fail_if_no_peer_cert: true, protocol_options: [idle_timeout: 60_000]] ++ tls.server}

    start_child.(Supervisor.child_spec(server, id: ref))

    incus = %{agent: agent, env: %{"CREDENTIALS_DIRECTORY" => directory}}
    url = "https://localhost:#{:ranch.get_port(ref)}"
    name(incus, %{"url" => url, "fingerprint" => tls.fingerprint})
    incus
  end

  @doc "Tells providers that start from now on another address or fingerprint."
  def name(%{env: %{"CREDENTIALS_DIRECTORY" => directory}}, changes) do
    path = Path.join(directory, "incus.json")

    server =
      case File.read(path) do
        {:ok, text} -> Jason.decode!(text)
        _ -> %{}
      end

    File.write!(path, Jason.encode!(Map.merge(server, changes)))
  end

  @doc "Changes the state under `path`."
  def change(%{agent: agent}, path, value), do: Agent.update(agent, &put_in(&1, path, value))

  @doc """
  Ends the operation. Like the real one, this Incus forgets it five seconds later. An
  operation in the state `:running` keeps a request that waits for it until then.
  """
  def finish(incus, status \\ 200),
    do: change(incus, [:operations, @operation], {:ended, status, now()})

  @doc "Ends the operation during the next wait, whose connection stays open without an answer."
  def finish_silently(incus), do: change(incus, [:operations, @operation], :stalls)

  @doc "How often Incus was asked to wait for the operation."
  def waits(incus) do
    Enum.count(requests(incus), fn {_, path, query, _} ->
      String.ends_with?(path, "/wait") and query["timeout"] != "0"
    end)
  end

  @doc "What the state has under `path` at first."
  def default(path), do: get_in(state(), path)

  @doc "Every request so far as `{method, path, query, body}`."
  def requests(%{agent: agent}), do: Agent.get(agent, &Enum.reverse(&1.requests))

  @doc "The requests that could change something."
  def writes(incus),
    do: for({method, _, _, _} = write <- requests(incus), method != "GET", do: write)

  @doc "Incus's answer to a create that it accepted."
  def accepted(status \\ 103) do
    operation = operation(status)

    {202,
     %{
       "type" => "async",
       "status" => "Operation created",
       "status_code" => 100,
       "operation" => "/1.0/operations/" <> @operation,
       "metadata" => operation
     }}
  end

  @doc "Takes every project off the certificate, which stays trusted and restricted."
  def close_projects(incus), do: change(incus, [:certificates, "provider", "projects"], [])

  def refusal(status, message \\ "refused"),
    do: {status, %{"type" => "error", "error_code" => status, "error" => message}}

  def operation(status) do
    %{
      "id" => @operation,
      "class" => "task",
      "description" => "Creating instance",
      "status" => %{103 => "Running", 200 => "Success", 400 => "Failure"}[status],
      "status_code" => status,
      "resources" => %{"instances" => ["/1.0/instances/web"]},
      "metadata" => %{},
      "may_cancel" => false,
      "err" => if(status == 400, do: "no space left", else: ""),
      "location" => "none"
    }
  end

  @doc "An instance as Incus returns it."
  def instance(name, changes \\ %{}) do
    Map.merge(
      %{
        "name" => name,
        "description" => "",
        "type" => "container",
        "status" => "Running",
        "status_code" => 103,
        "architecture" => "aarch64",
        "project" => "agents",
        "location" => "none",
        "profiles" => ["default"],
        "ephemeral" => false,
        "stateful" => false,
        "created_at" => "2026-12-01T10:00:00Z",
        "last_used_at" => "2026-12-02T10:00:00Z",
        "config" => %{},
        "devices" => %{},
        "expanded_config" => %{"limits.memory" => "1GiB"},
        "expanded_devices" => %{"root" => %{"type" => "disk", "path" => "/", "pool" => "default"}}
      },
      changes
    )
  end

  defp state do
    %{
      server: %{"auth_user_method" => "tls", "auth_user_name" => "provider"},
      certificates: %{
        "provider" => %{"type" => "client", "restricted" => true, "projects" => ["agents"]}
      },
      projects: %{
        "agents" => %{"config" => %{"restricted" => "true"}},
        "default" => %{"config" => %{}}
      },
      aliases: %{"web" => @image},
      images: %{@image => %{}, @other_image => %{}},
      profiles: %{
        "default" => %{
          "config" => %{"limits.memory" => "1GiB"},
          "devices" => %{
            "root" => %{
              "type" => "disk",
              "path" => "/",
              "pool" => "default",
              "size" => "10GiB"
            },
            "eth0" => %{"type" => "nic", "network" => "agents0"}
          }
        }
      },
      operations: %{@operation => 103},
      instances: [instance("web"), instance("db", %{"type" => "virtual-machine"})],
      resources: %{"memory" => %{"total" => 16_000, "used" => 6_000}},
      pools: %{"default" => %{"space" => %{"total" => 900_000, "used" => 100_000}}},
      pool_lists: %{},
      instance_state: %{"status" => "Running", "status_code" => 103, "pid" => 4711},
      create: fn _ -> accepted() end,
      before: fn _ -> :ok end
    }
  end

  @impl Plug
  def init(agent), do: agent

  @impl Plug
  def call(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    body = if body != "", do: Jason.decode!(body)
    query = URI.decode_query(conn.query_string)
    request = {conn.method, conn.request_path, query, body}
    Agent.get(agent, & &1.before).(request)
    state = Agent.get_and_update(agent, &{&1, %{&1 | requests: [request | &1.requests]}})
    path = tl(conn.path_info)

    case not_covered(conn.method, path, query, state) ||
           answer(conn.method, path, query, body, wait(path, query, state, agent)) do
      :hang_up ->
        {_, request} = conn.adapter
        Process.exit(request.pid, :kill)
        conn

      {status, body} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("etag", "native-etag")
        |> send_resp(status, Jason.encode!(body))
    end
  end

  # The answer if the certificate is restricted and lacks the project of the request.
  defp not_covered(method, path, query, %{certificates: certificates} = state) do
    project = if query["all-projects"] != "true", do: project(method, path, query, state)

    with true <- is_binary(project),
         %{"restricted" => true, "projects" => projects} <- certificates["provider"],
         false <- project in List.wrap(projects) do
      if {method, path} == {"GET", ["instances"]},
        do: sync([]),
        else: refusal(403, ~s(User does not have permission for project "#{project}"))
    else
      _ -> nil
    end
  end

  defp project("GET", ["projects", name], _, _), do: name
  defp project(_, ["instances" | _], query, _), do: query["project"] || "default"

  defp project(_, ["operations", id | _], query, state),
    do: known(state, id) && (query["project"] || "default")

  defp project(_, _, _, _), do: nil

  # The state of an operation, or `nil` once Incus has forgotten it.
  defp known(state, id) do
    case state.operations[id] do
      {:ended, status, at} -> if now() - at < 5_000, do: status
      other -> other
    end
  end

  # A wait ends with the operation, or when its time is over.
  defp wait(["operations", id, "wait"], %{"timeout" => seconds}, state, agent),
    do: wait_until(id, state, agent, now() + 1_000 * String.to_integer(seconds))

  defp wait(_, _, state, _), do: state

  defp wait_until(id, state, agent, deadline) do
    case state.operations[id] do
      :stalls ->
        finish(%{agent: agent})
        Process.sleep(:infinity)

      :running ->
        if now() < deadline do
          Process.sleep(10)
          wait_until(id, Agent.get(agent, & &1), agent, deadline)
        else
          state
        end

      _ ->
        state
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp answer("GET", [], _, _, state) do
    sync(
      Map.merge(
        %{
          "api_version" => "1.0",
          "api_status" => "stable",
          "auth" => "trusted",
          "api_extensions" => ~w(projects instance_all_projects resources storage),
          "environment" => %{"server" => "incus", "server_clustered" => false}
        },
        state.server
      )
    )
  end

  defp answer("GET", ["certificates", id], _, _, state),
    do: found(state.certificates[id], %{"name" => id, "fingerprint" => id})

  defp answer("GET", ["projects"], _, _, state),
    do: sync(for name <- covered(state), do: "/1.0/projects/#{name}")

  defp answer("GET", ["projects", name], _, _, state),
    do: found(state.projects[name], %{"name" => name})

  defp answer("GET", ["profiles", name], _, _, state),
    do: found(state.profiles[name], %{"name" => name})

  defp answer("GET", ["images", "aliases", name], _, _, state) do
    target = state.aliases[name]
    found(target && %{"target" => target}, %{"name" => name, "type" => "container"})
  end

  defp answer("GET", ["images", id], _, _, state) do
    found(state.images[id], %{
      "fingerprint" => id,
      "type" => "container",
      "profiles" => ["default"],
      "properties" => %{}
    })
  end

  defp answer("GET", ["resources"], _, _, state), do: found(state.resources, %{})

  defp answer("GET", ["storage-pools"], query, _, state) do
    project = query["project"] || "default"
    config = state.projects[project]["config"] || %{}

    state.pool_lists[project] ||
      sync(for {name, _} <- state.pools, pool?(config, name), do: "/1.0/storage-pools/#{name}")
  end

  defp answer("GET", ["storage-pools", name, "resources"], _, _, state),
    do: found(state.pools[name], %{})

  defp answer("GET", ["instances"], %{"all-projects" => "true"} = query, _, state)
       when is_list(state.instances) do
    if is_map_key(query, "project"),
      do: refusal(400, "Cannot specify a project when requesting all projects"),
      else: sync(Enum.filter(state.instances, &(&1["project"] in [nil | covered(state)])))
  end

  defp answer("GET", ["instances"], query, _, %{instances: instances}) when is_list(instances) do
    type = query["instance-type"] || ""
    sync(for instance <- instances, type in ["", instance["type"]], do: instance)
  end

  defp answer("GET", ["instances" | _], _, _, %{instances: {_, _} = answer}), do: answer

  defp answer("GET", ["instances", name | rest], _, _, state) when rest in [[], ["state"]] do
    instance = Enum.find(state.instances, &(&1["name"] == name))
    found(instance && if(rest == [], do: instance, else: state.instance_state), %{})
  end

  defp answer("GET", ["operations", id, "wait"], query, _, state) do
    case known(state, id) do
      nil ->
        refusal(404, "Operation not found")

      # The test says what the operation came to while Incus was asked to wait.
      {:after_wait, status} ->
        sync(operation(if(query["timeout"] == "0", do: 103, else: status)))

      :running ->
        sync(operation(103))

      status when is_integer(status) ->
        sync(operation(status))

      answer ->
        answer
    end
  end

  defp answer("POST", ["instances"], _, body, state), do: state.create.(body)
  defp answer(_, _, _, _, _), do: refusal(404, "not found")

  defp pool?(config, name) do
    access = config["restricted.storage-pools.access"] || ""

    config["limits.disk.pool." <> name] != "0" and
      (config["restricted"] != "true" or access == "" or name in String.split(access, ","))
  end

  defp covered(%{certificates: %{"provider" => certificate}, projects: projects}) do
    names = Map.keys(projects)

    if certificate["restricted"],
      do: Enum.filter(names, &(&1 in certificate["projects"])),
      else: names
  end

  defp found(nil, _), do: refusal(404, "not found")
  defp found({_, _} = answer, _), do: answer
  defp found(data, extra), do: sync(Map.merge(extra, data))

  defp sync(metadata) do
    {200,
     %{"type" => "sync", "status" => "Success", "status_code" => 200, "metadata" => metadata}}
  end

  # A self-signed certificate, as Incus has, and the files that systemd would pass to
  # the provider.
  defp identities(directory) do
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    name = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}
    server = :public_key.pkix_test_root_cert(~c"incus", [extensions: [name]] ++ key)

    %{server_config: trust, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: key, intermediates: [], peer: key},
        client_chain: %{root: key, intermediates: [], peer: key}
      })

    {type, der} = client[:key]
    entry = &:public_key.pem_encode([{&1, &2, :not_encrypted}])
    File.write!(Path.join(directory, "incus-client.crt"), entry.(:Certificate, client[:cert]))
    File.write!(Path.join(directory, "incus-client.key"), entry.(type, der))

    %{
      server: [cert: server.cert, key: der(server.key), cacerts: trust[:cacerts]],
      fingerprint: Base.encode16(:crypto.hash(:sha256, server.cert), case: :lower)
    }
  end

  defp der(key), do: {:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, key)}
end
