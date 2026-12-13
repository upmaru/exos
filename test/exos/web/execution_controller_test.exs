defmodule ExOS.Web.ExecutionControllerTest do
  use ExOS.ConnCase

  alias ExOS.{Admission, Executions, Journal, Repo, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.Entry

  @input %{"name" => "private-workload-name"}
  @step %{
    "step_id" => "create",
    "operation_id" => "incus_instance_create",
    "contract_version" => "1",
    "input" => @input
  }
  @submission %{"dispatch_id" => "dispatch-first", "steps" => [@step]}
  @scopes ["executions.read", "executions.submit"]

  setup do
    {public, private} = keypair()
    :ok = Keys.put(seed(public))
    previous = Application.fetch_env(:exos, Executions)
    grants = %{read_own: true, submit: [{"incus_instance_create", "1", @input}]}

    Application.put_env(:exos, Executions, %{
      {"macus", "owner", host_id()} => grants,
      {"macus", "other", host_id()} => grants
    })

    on_exit(fn ->
      Keys.put({:error, :no_seed})

      case previous do
        {:ok, config} -> Application.put_env(:exos, Executions, config)
        :error -> Application.delete_env(:exos, Executions)
      end
    end)

    {:ok, key: private}
  end

  defp delivery(key, method, path, bytes, extra) do
    headers = if method == "POST", do: [{"content-type", "application/json"}], else: []
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    claims =
      claims(
        Map.merge(
          %{
            "host" => "macus.internal",
            "method" => method,
            "path" => path,
            "api_version" => "1",
            "scopes" => @scopes,
            "headers_sha256" => Headers.sha256(headers),
            "body" => %{"length" => byte_size(bytes), "sha256" => digest}
          },
          extra
        )
      )

    request = signed_request(claims, key, headers)
    {:ok, admitted} = Admission.admit(request)

    conn =
      build_conn()
      |> Map.put(:host, claims["host"])
      |> put_req_header("exos-assertion", request.assertion)
      |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
      |> put_req_header("exos-principal", "forged")
      |> put_req_header("content-length", to_string(byte_size(bytes)))

    Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
  end

  defp submit(key, body \\ @submission, extra \\ %{}) do
    bytes = Jason.encode!(body)
    delivery(key, "POST", "/executions", bytes, extra) |> post("/executions", bytes)
  end

  defp status(key, path, extra \\ %{}) do
    delivery(key, "GET", path, "", extra) |> get(path)
  end

  test "returns a durable, attributable receipt and an authorized status resource", %{key: key} do
    conn = submit(key)

    assert %{
             "execution_id" => id,
             "stage" => "recorded",
             "journal_sequence" => seq,
             "steps" => [%{"step_id" => "create", "stage" => "recorded"}]
           } = receipt = json_response(conn, 202)

    assert {:ok, ^id} = UUIDv7.cast(id)
    assert [path] = get_resp_header(conn, "location")
    assert path == "/executions/" <> id
    assert %Execution{principal: "owner", journal_sequence: ^seq} = Repo.get!(Execution, id)
    entry = Repo.get!(Entry, seq)
    assert entry.kind == "execution_recorded"
    assert %{"execution_id" => ^id, "admission_sequence" => 1} = Journal.metadata(entry)
    refute entry.metadata =~ "private-workload-name"
    assert {:ok, 2} = Journal.verify_chain()
    assert json_response(status(key, path), 200) == receipt

    assert %{"error" => %{"code" => "execution_not_found"}} =
             json_response(status(key, path, %{"principal" => "other"}), 404)

    assert json_response(get(build_conn(), path), 400)
  end

  test "fresh assertions recover an identical dispatch without extending the deadline", %{
    key: key
  } do
    deadline = now() + 30_000
    receipt = json_response(submit(key, @submission, %{"deadline" => deadline}), 202)
    assert receipt["deadline"] == deadline
    assert json_response(submit(key), 202) == receipt
    assert Repo.aggregate(Execution, :count) == 1
    assert Repo.get_by!(Entry, kind: "execution_recorded").sequence == receipt["journal_sequence"]
    changed = %{@submission | "steps" => [%{@step | "step_id" => "other"}]}

    for conn <- [submit(key, changed), submit(key, @submission, %{"principal" => "other"})] do
      assert %{"error" => %{"code" => "dispatch_conflict"}} = json_response(conn, 409)
      refute conn.resp_body =~ receipt["execution_id"]
    end

    Application.delete_env(:exos, Executions)
    assert json_response(submit(key), 403)
    assert json_response(status(key, "/executions/" <> receipt["execution_id"]), 403)
    assert Repo.aggregate(Execution, :count) == 1
  end

  test "concurrent deliveries with fresh assertions create one execution", %{key: key} do
    ids =
      1..5
      |> Task.async_stream(fn _ -> json_response(submit(key), 202)["execution_id"] end)
      |> Enum.map(fn {:ok, id} -> id end)

    assert [id] = Enum.uniq(ids)
    assert Repo.one!(Execution).id == id
    assert Repo.get_by!(Entry, kind: "execution_recorded")
    assert {:ok, 6} == Journal.verify_chain()
  end

  test "the verified inline body alone determines the submission", %{key: key} do
    bytes = Jason.encode!(@submission)
    conn = delivery(key, "POST", "/executions", bytes, %{})
    changed = String.replace(bytes, "first", "other")

    assert %{"error" => %{"code" => "body_integrity"}} =
             json_response(post(conn, "/executions", changed), 403)

    assert json_response(post(conn, "/executions", bytes), 401)
    assert Repo.aggregate(Execution, :count) == 0
    refute Repo.get_by(Entry, kind: "execution_recorded")
  end

  test "does not collapse duplicate keys in a signed request", %{key: key} do
    bytes = Jason.encode!(@submission) |> String.replace(~s("name":), ~s("name":"other","name":))
    conn = delivery(key, "POST", "/executions", bytes, %{})
    assert_error_sent 400, fn -> post(conn, "/executions", bytes) end
    assert Repo.aggregate(Execution, :count) == 0
  end

  test "rejects invalid envelopes, unsupported versions and routing arguments", %{key: key} do
    for invalid <- [
          [],
          [@step, @step],
          [Map.delete(@step, "step_id")],
          [Map.put(@step, "principal", "owner")],
          [%{@step | "input" => %{"target_id" => host_id()}}],
          [%{@step | "input" => %{"idempotency_key" => "private"}}]
        ] do
      assert json_response(submit(key, %{@submission | "steps" => invalid}), 400)
    end

    assert json_response(submit(key, Map.delete(@submission, "dispatch_id")), 400)

    for extra <- [%{"api_version" => "2"}, %{"generation" => 2}] do
      assert json_response(submit(key, @submission, extra), 400)
    end

    assert Repo.aggregate(Execution, :count) == 0
  end

  test "requires both signed authority and a matching host grant", %{key: key} do
    for extra <- [
          %{"scopes" => ["executions.read"]},
          %{"scopes" => ["executions.submit"]},
          %{"principal" => "unlisted"}
        ] do
      assert json_response(submit(key, @submission, extra), 403)
    end

    for changed <- [
          %{"contract_version" => "2"},
          %{"operation_id" => "unknown"},
          %{"input" => %{}}
        ] do
      assert json_response(
               submit(key, %{@submission | "steps" => [Map.merge(@step, changed)]}),
               403
             )
    end

    assert json_response(
             submit(key, @submission, %{"issued_at" => now() - 500, "deadline" => now() - 1}),
             401
           )

    Application.delete_env(:exos, Executions)
    assert json_response(submit(key), 403)
    assert Repo.aggregate(Execution, :count) == 0
  end

  test "expiry is journaled once and redelivery never reopens the receipt", %{key: key} do
    first = submit(key)
    [path] = get_resp_header(first, "location")
    id = json_response(first, 202)["execution_id"]
    Repo.update_all(Execution, set: [deadline: now() - 1])

    assert %{"stage" => "not_submitted", "execution_id" => ^id} =
             closed = json_response(status(key, path), 200)

    assert json_response(submit(key), 202) == closed
    assert Repo.get!(Execution, id).stage == "not_submitted"

    assert Repo.get_by!(Entry, kind: "execution_not_submitted").sequence ==
             closed["journal_sequence"]

    assert {:ok, 5} = Journal.verify_chain()
  end

  test "a failed receipt insert rolls back its journal entry", %{key: key} do
    Repo.query!(
      "CREATE TRIGGER reject_receipt BEFORE INSERT ON executions BEGIN SELECT RAISE(ABORT, 'unavailable'); END"
    )

    assert %{"error" => %{"code" => "journal_unavailable"}} = json_response(submit(key), 503)
    assert Repo.aggregate(Execution, :count) == 0
    assert {:ok, 1} = Journal.verify_chain()
    Repo.query!("DROP TRIGGER reject_receipt")
    assert json_response(submit(key), 202)
    assert {:ok, 3} = Journal.verify_chain()
  end
end
