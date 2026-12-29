defmodule ExOS.IncusAccess.ScriptedIncus do
  @moduledoc """
  An Incus for tests: its certificates and projects on a Unix socket, and a TLS listener
  that serves its own certificate. It records every request.

  Like Incus 7.0.1 it checks an ETag, takes the beginning of a fingerprint, refuses a project
  that does not exist, takes a deleted one off each certificate and follows a renamed one.

  `:hook` gets the method and path of each request and decides what happens to it: `:ok`,
  `:lost` (it is done, and nobody hears of it), or a status with which it is refused.
  """

  alias ExOS.IncusAccess.Certificate

  @fields ~w(name type restricted projects description certificate)

  @doc "Starts one below `directory`. Its state is a map that `change/2` can replace."
  def start(directory) do
    tls =
      :public_key.pkix_test_root_cert(~c"incus", key: {:namedCurve, :secp384r1}, digest: :sha384)

    ref = make_ref()

    state = %{
      certificates: [],
      projects: %{"agents" => %{"restricted" => "true"}, "default" => %{}},
      fingerprint: fingerprint(tls.cert),
      address: "",
      auth: "trusted",
      hook: fn _, _ -> :ok end,
      requests: []
    }

    {:ok, agent} = Agent.start_link(fn -> state end)
    incus = %{agent: agent, socket: Path.join(directory, "incus.sock"), tls: tls, ref: ref}
    :ok = resume(incus)
    incus
  end

  def stop(incus) do
    :ok = :cowboy.stop_listener(incus.ref)
    _ = File.rm(incus.socket)
    :ok
  end

  def resume(incus) do
    dispatch = :cowboy_router.compile([{:_, [{:_, __MODULE__, incus.agent}]}])
    options = [ip: {:local, incus.socket}, port: 0]
    {:ok, _} = :cowboy.start_clear(incus.ref, options, %{env: %{dispatch: dispatch}})
    :ok
  end

  @doc "A TLS listener on a port of its own, with the certificate of `tls`. Returns the port."
  def serve(tls) do
    key = {:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, tls.key)}
    options = [cert: tls.cert, key: key, ip: {127, 0, 0, 1}, active: false, log_level: :none]
    {:ok, socket} = :ssl.listen(0, options)
    pid = spawn_link(fn -> receive(do: (:go -> shake_hands(socket))) end)
    :ok = :ssl.controlling_process(socket, pid)
    send(pid, :go)
    {:ok, {_, port}} = :ssl.sockname(socket)
    port
  end

  defp shake_hands(listener) do
    with {:ok, socket} <- :ssl.transport_accept(listener) do
      spawn(fn -> :ssl.handshake(socket, 5_000) end)
      shake_hands(listener)
    end
  end

  def get(incus), do: Agent.get(incus.agent, & &1)
  def change(incus, fun), do: Agent.update(incus.agent, fun)
  def hook(incus, hook), do: change(incus, &%{&1 | hook: hook})

  @doc "Every request since the last call, as `{method, path, body}`."
  def requests(incus),
    do: Agent.get_and_update(incus.agent, &{Enum.reverse(&1.requests), %{&1 | requests: []}})

  @doc "Those that could change something."
  def writes(incus), do: Enum.reject(requests(incus), &(elem(&1, 0) == "GET"))

  @doc "Puts an entry into Incus, as an administrator does. Returns its fingerprint."
  def add(incus, changes) do
    {:ok, %{certificate: pem}} = Certificate.make("somebody", System.system_time(:millisecond))
    entry = entry(Map.merge(%{"certificate" => pem}, changes))
    change(incus, &%{&1 | certificates: &1.certificates ++ [entry]})
    entry["fingerprint"]
  end

  @doc "Changes the entry with this fingerprint by hand. `nil` removes it."
  def edit(incus, fingerprint, nil), do: each(incus, fingerprint, fn _ -> [] end)
  def edit(incus, fingerprint, changes), do: each(incus, fingerprint, &[Map.merge(&1, changes)])

  defp each(incus, fingerprint, fun) do
    fun = &if(&1["fingerprint"] == fingerprint, do: fun.(&1), else: [&1])
    change(incus, &%{&1 | certificates: Enum.flat_map(&1.certificates, fun)})
  end

  def project(incus, name, config),
    do: change(incus, &put_in(&1, [:projects, name], config))

  def rename(incus, name, new) do
    replace = fn names -> Enum.map(names, &if(&1 == name, do: new, else: &1)) end

    change(incus, fn state ->
      {config, projects} = Map.pop!(state.projects, name)
      %{follow(state, replace) | projects: Map.put(projects, new, config)}
    end)
  end

  def drop(incus, name) do
    change(incus, fn state ->
      %{follow(state, &List.delete(&1, name)) | projects: Map.delete(state.projects, name)}
    end)
  end

  defp follow(state, fun) do
    certificates = for entry <- state.certificates, do: Map.update!(entry, "projects", fun)
    %{state | certificates: certificates}
  end

  defp entry(fields) do
    [{:Certificate, der, _}] = :public_key.pem_decode(fields["certificate"])

    %{"type" => "client", "restricted" => false, "projects" => [], "description" => ""}
    |> Map.merge(fields)
    |> Map.put("fingerprint", fingerprint(der))
  end

  def fingerprint(der), do: Base.encode16(:crypto.hash(:sha256, der), case: :lower)

  @doc false
  def init(request, agent) do
    {:ok, body, request} = :cowboy_req.read_body(request)
    method = :cowboy_req.method(request)
    path = :cowboy_req.path(request)
    body = if body != "", do: JSON.decode!(body)
    etag = :cowboy_req.header("if-match", request, nil)
    hook = Agent.get(agent, & &1.hook)

    # The hook may wait, so it does not run in the agent.
    verdict = hook.(method, path)

    {status, metadata, new} =
      Agent.get_and_update(agent, fn state ->
        state = %{state | requests: [{method, path, body} | state.requests]}

        case is_integer(verdict) || answer(method, tl(String.split(path, "/")), body, etag, state) do
          true -> {{verdict, nil, nil}, state}
          {status, metadata, state} -> {{status, metadata, etag(metadata)}, state}
          {status, metadata} -> {{status, metadata, etag(metadata)}, state}
        end
      end)

    if verdict == :lost, do: Process.exit(request.pid, :kill)
    headers = %{"content-type" => "application/json", "etag" => new || ""}
    {:ok, :cowboy_req.reply(status, headers, envelope(status, metadata), request), agent}
  end

  defp envelope(status, metadata) when status < 400,
    do: JSON.encode!(%{type: "sync", status: "Success", status_code: 200, metadata: metadata})

  defp envelope(status, _),
    do: JSON.encode!(%{type: "error", error: "refused", error_code: status})

  defp etag(metadata), do: Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(metadata)))

  defp answer("GET", ["1.0"], _, _, state) do
    {200,
     %{
       "api_version" => "1.0",
       "api_extensions" => [],
       "auth" => state.auth,
       "config" =>
         if(state.address == "", do: %{}, else: %{"core.https_address" => state.address}),
       "environment" => %{"certificate_fingerprint" => state.fingerprint}
     }}
  end

  defp answer("GET", ["1.0", "certificates"], _, _, state),
    do: {200, for(entry <- state.certificates, do: null_projects(entry))}

  defp answer("POST", ["1.0", "certificates"], body, _, state) do
    pem =
      :public_key.pem_encode([
        {:Certificate, Base.decode64!(body["certificate"]), :not_encrypted}
      ])

    entry = body |> Map.take(@fields) |> Map.put("certificate", pem) |> entry()

    cond do
      Enum.any?(state.certificates, &(&1["fingerprint"] == entry["fingerprint"])) -> {409, nil}
      Enum.any?(entry["projects"], &(not is_map_key(state.projects, &1))) -> {400, nil}
      true -> {201, nil, %{state | certificates: state.certificates ++ [entry]}}
    end
  end

  defp answer(method, ["1.0", "certificates", prefix], body, etag, state) do
    case Enum.filter(state.certificates, &String.starts_with?(&1["fingerprint"], prefix)) do
      [entry] -> one(method, entry, body, etag, state)
      _ -> {404, nil}
    end
  end

  defp answer("GET", ["1.0", "projects", name], _, _, state) do
    name = URI.decode(name)

    case state.projects do
      %{^name => config} -> {200, %{"name" => name, "config" => config}}
      _ -> {404, nil}
    end
  end

  defp answer(_, _, _, _, _), do: {500, nil}

  # Go writes an empty list that was never set as null.
  defp null_projects(%{"projects" => []} = entry), do: %{entry | "projects" => nil}
  defp null_projects(entry), do: entry

  defp one("GET", entry, _, _, _), do: {200, null_projects(entry)}

  defp one("DELETE", entry, _, _, state),
    do: {200, nil, %{state | certificates: List.delete(state.certificates, entry)}}

  defp one("PUT", entry, body, etag, state) do
    cond do
      etag not in [nil, "", etag(null_projects(entry))] ->
        {412, nil}

      Enum.sort(Map.keys(body)) != Enum.sort(@fields) ->
        {400, nil}

      Enum.any?(body["projects"], &(not is_map_key(state.projects, &1))) ->
        {400, nil}

      true ->
        new = entry(body)
        certificates = Enum.map(state.certificates, &if(&1 == entry, do: new, else: &1))
        {200, nil, %{state | certificates: certificates}}
    end
  end
end
