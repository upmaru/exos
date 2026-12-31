defmodule ExOS.GovernedWriteCase do
  @moduledoc """
  Governed writes through the signed routes, with the scripted provider of
  `ExOS.GovernedFixture`. `{:planned, _}` and `{:called, _, _}` count every contact with it.
  """
  import ExOS.DataCase, only: [between_queries: 1]
  import ExOS.GatewayFixtures
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Ecto.Query, only: [from: 2]
  import Phoenix.ConnTest
  import Plug.Conn

  alias ExOS.{Admission, CanonicalJSON, Dispatcher, Executions, GovernedFixture, Journal, Repo}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approval, Approvals, Governance, Registry}
  alias ExOS.Executions.{Decision, Execution, Pending}
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal.Entry
  alias ExOS.Policy.{Authority, Document, Store}
  alias ExOS.SealReader
  alias Teals.MLDSA65

  @endpoint ExOS.Web.Endpoint
  @submit ~w(executions.mutate executions.read executions.submit incus.write)
  @input %{"project" => "agents", "name" => "private-name"}

  defmacro __using__(_) do
    quote do
      use ExOS.ConnCase
      import ExOS.GovernedWriteCase
      setup :governed_writes
    end
  end

  @doc """
  A policy that lets two agents write and `owner` approve, behind one signing key.

  The tag `mode` picks its mode. In `baseline` the host configuration has nothing about the
  write. In the others it has the entry that they need.
  """
  def governed_writes(context) do
    {public, key} = keypair()
    :ok = Keys.put(two_gateways(public))
    start_supervised!({GovernedFixture, self()})
    :ok = Registry.register(GovernedFixture.Write)
    keys = [Dispatcher, Executions, Approvals, Governance]
    previous = for k <- keys, do: {k, Application.fetch_env(:exos, k)}

    on_exit(fn ->
      for pid <- waiting(), do: DynamicSupervisor.terminate_child(Pending.Supervisor, pid)
      Registry.withdraw("fixture.create")
      Keys.put({:error, :no_seed})

      Enum.each(previous, fn
        {k, {:ok, value}} -> Application.put_env(:exos, k, value)
        {k, :error} -> Application.delete_env(:exos, k)
      end)
    end)

    # No entry of the host names a caller or an approver.
    for k <- keys, do: Application.delete_env(:exos, k)
    open(Map.get(context, :mode, :baseline))
    grants()
    {:ok, key: key}
  end

  defp open(:baseline) do
    start_supervised!({Store, mode: :baseline, issuer: "macus", target: host_id()})
    baseline()
  end

  defp open(:standalone) do
    GovernedFixture.allow_writes(["agents"])
    start_supervised!({Store, mode: :standalone, issuer: "macus", target: host_id()})
  end

  defp open(:enrolled) do
    GovernedFixture.allow_writes(["agents"])
    {public, private} = keypair()
    # Only the enrolled test signs these documents. Its key dies with the test process.
    Process.put({__MODULE__, :authority}, private)
    options = [mode: :enrolled, issuer: "macus", target: host_id(), generation: 3]
    start_supervised!({Store, [keys: %{"k1" => public}] ++ options})
  end

  @doc "A baseline that opens more projects and names more agents than the owner grants do."
  def baseline(overrides \\ %{}) do
    projects = ["agents", "builds" | for(n <- 10..42, do: "p#{n}")]
    people = ["agent:claude", "agent:pi"]
    wide = GovernedFixture.grant(%{"namespaces" => projects, "principals" => people})
    fields = Map.merge(%{"grants" => [wide], "revision" => revision()}, overrides)
    {:ok, :activated} = Store.activate(GovernedFixture.document("baseline", fields))
  end

  # Also called by the scripted provider, in a process of ExOS.
  defp revision, do: System.unique_integer([:positive, :monotonic])

  # The same key signs for both, so only the name of the gateway tells them apart.
  defp two_gateways(public) do
    {reader, _} = reader()
    keys = [{"k1", public, %{}}]

    {:ok, seed} =
      Seed.parse(
        seed_document([{"macus", keys}, {"opsmaru", keys}], %{
          "reader" => SealReader.document(reader),
          "targets" => [host_id(), "exos-vz-2"]
        })
      )

    seed
  end

  @doc "What the mode has for the grants: those of the owner, or its one document."
  def grants(overrides \\ %{}) do
    fields = Map.put(overrides, "revision", revision())

    case Store.mode() do
      :baseline ->
        bytes = GovernedFixture.document("owner_grants", fields)
        {:ok, :activated} = Store.activate_owner_grants(bytes, "owner")

      :standalone ->
        bytes = GovernedFixture.document("standalone", Map.put(fields, "issuer", "macus"))
        {:ok, :activated} = Store.activate(bytes)

      :enrolled ->
        central(GovernedFixture.document("central", Map.put(fields, "issuer", "macus")))
    end
  end

  # The authority signs its document, and that it is still the current one.
  defp central(bytes) do
    private = Process.get({__MODULE__, :authority})
    {:ok, signature} = MLDSA65.sign(private, Authority.policy_message(bytes))
    {:ok, :activated} = Store.activate(bytes, %{key_id: "k1", signature: signature})
    {:ok, document} = Document.parse(bytes)
    {:ok, challenge} = Store.challenge()

    payload =
      challenge
      |> Map.merge(%{
        "revision" => document.revision,
        "digest" => document.digest,
        "issued_at" => System.os_time(:millisecond)
      })
      |> CanonicalJSON.encode!()

    {:ok, signature} = MLDSA65.sign(private, Authority.confirmation_message(payload))
    :ok = Store.confirm(payload, %{key_id: "k1", signature: signature})
    {:ok, :activated}
  end

  def waiting do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Pending.Supervisor), do: pid
  end

  def submit_scopes, do: @submit

  @doc "A request with a signed assertion. The gateway also covers the `more` headers."
  def signed(key, method, path, body, claims, more \\ []) do
    bytes = if body, do: Jason.encode!(body), else: ""
    headers = if body, do: [{"content-type", "application/json"} | more], else: more
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    request =
      %{
        "host" => "macus.internal",
        "method" => method,
        "path" => path,
        "api_version" => "1",
        "headers_sha256" => Headers.sha256(headers),
        "body" => %{"length" => byte_size(bytes), "sha256" => digest}
      }
      |> Map.merge(claims)
      |> claims()
      |> signed_request(key, headers)

    {:ok, admitted} = Admission.admit(request)

    conn =
      build_conn()
      |> Map.put(:host, "macus.internal")
      |> put_req_header("exos-assertion", request.assertion)
      |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
      |> put_req_header("content-length", to_string(byte_size(bytes)))

    conn = Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
    if method == "GET", do: get(conn, path), else: post(conn, path, bytes)
  end

  # A submission that passed admission and has not reached the intake.
  def admitted(key, body, claims \\ %{}) do
    bytes = Jason.encode!(body)
    headers = [{"content-type", "application/json"}]
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    {:ok, admitted} =
      %{
        "host" => "macus.internal",
        "method" => "POST",
        "path" => "/executions",
        "api_version" => "1",
        "headers_sha256" => Headers.sha256(headers),
        "body" => %{"length" => byte_size(bytes), "sha256" => digest}
      }
      |> Map.merge(%{"principal" => "agent:claude", "scopes" => @submit})
      |> Map.merge(claims)
      |> claims()
      |> signed_request(key, headers)
      |> Admission.admit()

    admitted
  end

  def body(input, changes \\ %{}, dispatch \\ assertion_id()) do
    step = %{
      "step_id" => "create",
      "operation_id" => "fixture.create",
      "contract_version" => "1",
      "input" => input
    }

    %{"dispatch_id" => dispatch, "nonce" => nonce(), "steps" => [Map.merge(step, changes)]}
  end

  def submit(key, body, claims \\ %{}) do
    agent = %{"principal" => "agent:claude", "scopes" => @submit}
    signed(key, "POST", "/executions", body, Map.merge(agent, claims))
  end

  def submitted(key, input \\ @input) do
    receipt = json_response(submit(key, body(input)), 202)
    assert_received {:planned, ^input}
    receipt["execution_id"]
  end

  @doc "What an approver has seen and answers."
  def decision(id, choice, changes \\ %{}) do
    plan = Repo.get!(Approval, id).plan_sha256
    Map.merge(%{"step_id" => "create", "plan_sha256" => plan, "decision" => choice}, changes)
  end

  @doc "Sends the body to the route of the decision, as `owner` if the claims do not say."
  def post_decision(key, id, body, claims \\ %{}) do
    owner = %{"principal" => "owner", "scopes" => ["approvals.decide"]}
    signed(key, "POST", "/executions/#{id}/approvals", body, Map.merge(owner, claims))
  end

  @doc "The same, with only the decision or the code of the refusal."
  def decide(key, id, body, claims \\ %{}) do
    conn = post_decision(key, id, body, claims)

    case Jason.decode!(conn.resp_body) do
      %{"decision" => decision} = answer when conn.status == 200 ->
        assert answer == %{
                 "execution_id" => id,
                 "step_id" => body["step_id"],
                 "decision" => decision
               }

        {:ok, decision}

      %{"error" => %{"code" => code}} ->
        {conn.status, code}
    end
  end

  def approve(key, id),
    do: assert(decide(key, id, decision(id, "approve")) == {:ok, "approve"})

  @doc "Records the decision before dispatch. Repeating it through the route starts dispatch."
  def record_approval(id) do
    [{pid, _}] = Elixir.Registry.lookup(Pending.Names, id)
    %{plan: plan, run: nil} = :sys.get_state(pid)

    owner = %{
      gateway: "macus",
      principal: "owner",
      target: host_id(),
      scopes: ["approvals.decide"],
      deadline: System.os_time(:millisecond) + 30_000
    }

    {:ok, answer} = Decision.parse(decision(id, "approve"))
    assert {:ok, :approve} = Decision.decide(owner, id, answer, plan)
    assert %{current_state: "approved", intent_sequence: nil} = Repo.get!(Approval, id)
  end

  # Every answer about the execution, now and to a repeated submission, says the same.
  def status(key, id) do
    host = {"macus", "agent:claude", host_id()}
    Application.put_env(:exos, Executions, %{host => %{read_own: true}})
    claims = %{"principal" => "agent:claude", "scopes" => ["executions.read"]}
    shown = json_response(signed(key, "GET", "/executions/" <> id, nil, claims), 200)
    listed = json_response(signed(key, "GET", "/executions", nil, claims), 200)
    assert shown in listed["executions"]

    events = pages(key, "/activity", claims)

    Application.delete_env(:exos, Executions)

    last = List.last(for %{"payload" => %{"execution_id" => ^id} = e} <- events, do: e)
    fields = ["stage", "reason", "native_operation_id"]
    stage = Map.take(shown, fields)
    assert Map.take(last, fields) == stage
    assert [step] = shown["steps"]
    assert Map.delete(step, "step_id") == stage
    shown
  end

  # The write goes on after the approver's answer.
  def ended(id) do
    case Elixir.Registry.lookup(Pending.Names, id) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, _, _, _}, 15_000

      [] ->
        :ok
    end

    Repo.get!(Execution, id).current_state
  end

  def refused(conn, status, code) do
    assert %{"error" => %{"code" => ^code} = error} = json_response(conn, status)
    assert %{"code" => ^code} = List.last(entries("refusal"))
    error
  end

  def entries(kind) do
    for e <- Repo.all(from e in Entry, where: e.kind == ^kind, order_by: e.sequence),
        do: Journal.metadata(e)
  end

  def feed(key, principal, scopes, path \\ "/activity") do
    claims = %{"principal" => principal, "scopes" => scopes}

    events = pages(key, path, claims)

    sequences = for e <- events, do: e["payload"]["sequence"]
    assert sequences == Enum.uniq(sequences)
    for e <- events, do: {e["event"], e["payload"]}
  end

  @doc "Read past pages of policy changes even when the caller sees nothing on them."
  def pages(key, path, claims), do: pages(key, path, claims, 0)

  defp pages(key, path, claims, cursor) do
    page = json_response(signed(key, "GET", path <> "?after=#{cursor}", nil, claims), 200)
    rows = Map.fetch!(page, if(path == "/journal", do: "entries", else: "events"))

    if page["more"] do
      assert is_integer(page["after"]) and page["after"] > cursor
      rows ++ pages(key, path, claims, page["after"])
    else
      rows
    end
  end

  @doc "What a start of ExOS does to the waiting writes, with a new key for the digests."
  def restart do
    stop = fn -> Elixir.Supervisor.terminate_child(ExOS.Supervisor, ExOS.Capability.Runtime) end
    :ok = between_queries(stop)
    Approvals.create_plan_key()
    {:ok, _} = Elixir.Supervisor.restart_child(ExOS.Supervisor, ExOS.Capability.Runtime)
    :ok
  end
end
