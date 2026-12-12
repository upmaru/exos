defmodule ExOS.Web.ReceiverTest do
  use ExOS.ConnCase

  alias ExOS.{Admission, Assertion, Journal, Repo}
  alias ExOS.Assertion.Headers
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.Entry
  alias ExOS.Web.Receiver

  @bytes ~s({"steps":[]})
  @headers [{"content-type", "application/json"}]

  setup do
    {public, private} = keypair()
    :ok = Keys.put(seed(public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    {:ok, private: private}
  end

  defp descriptor(bytes) do
    %{
      "length" => byte_size(bytes),
      "sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    }
  end

  defp admitted(private, body \\ descriptor(@bytes)) do
    claims =
      claims(%{
        "host" => "macus.internal",
        "method" => "POST",
        "path" => "/executions",
        "body" => body,
        "headers_sha256" => Headers.sha256(@headers)
      })

    request = signed_request(claims, private, @headers)
    {:ok, admitted} = Admission.admit(request)

    build_conn()
    |> Map.put(:host, claims["host"])
    |> put_req_header("exos-assertion", request.assertion)
    |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
    |> put_req_header("content-length", to_string(byte_size(@bytes)))
    |> put_req_header("content-type", "application/json")
  end

  defp rejected(conn, bytes) do
    response = post(conn, "/executions", bytes)
    assert response.halted

    assert %{"error" => %{"code" => "body_integrity", "retryable" => false}} =
             json_response(response, 403)

    refute Map.has_key?(response.assigns, :admitted)
    assert %Plug.Conn.Unfetched{} = response.body_params
  end

  test "a substitution is refused before parsing or dispatch, with no bytes in the refusal", %{
    private: key
  } do
    changed = ~s({"steps":42})
    assert byte_size(changed) == byte_size(@bytes)
    rejected(admitted(key), changed)
    assert %Entry{} = refusal = Repo.get_by!(Entry, kind: "refusal")
    assert %{"code" => "body_integrity"} = Journal.metadata(refusal)
    refute refusal.metadata =~ "steps"
    assert {:ok, 2} = Journal.verify_chain()
  end

  test "framing, truncation, extra bytes and streamed descriptors fail closed", %{private: key} do
    rejected(admitted(key) |> delete_req_header("content-length"), @bytes)
    rejected(admitted(key) |> put_req_header("content-length", "2"), @bytes)
    rejected(admitted(key) |> put_req_header("transfer-encoding", "chunked"), @bytes)
    rejected(admitted(key, %{"streamed" => true}), @bytes)
    rejected(admitted(key), "{")
    rejected(admitted(key), @bytes <> " ")
    duplicate = {"content-length", to_string(byte_size(@bytes))}
    rejected(Map.update!(admitted(key), :req_headers, &[duplicate | &1]), @bytes)
  end

  test "only the verified bytes reach the JSON parser and the delivery cannot be reused", %{
    private: key
  } do
    conn = admitted(key)
    # Execution dispatch is a separate slice. The verified request falls through
    # to the existing unknown route until a controller owns it.
    assert %{"error" => %{"code" => "unknown_route"}} =
             conn |> post("/executions", @bytes) |> json_response(404)

    assert %{"error" => %{"code" => "assertion_replayed"}} =
             conn |> post("/executions", @bytes) |> json_response(401)
  end

  test "the receiver preserves the verified JSON and identity for the controller", %{private: key} do
    bytes = String.duplicate(" ", Assertion.max_inline_body() - byte_size(@bytes)) <> @bytes

    headers =
      admitted(key, descriptor(bytes))
      |> put_req_header("content-length", to_string(byte_size(bytes)))

    conn = Plug.Test.conn(:post, "http://macus.internal/executions", bytes)
    verified = Receiver.call(%{conn | req_headers: headers.req_headers}, [])
    assert verified.assigns.admitted.assertion.principal == "owner"

    opts =
      Plug.Parsers.init(
        parsers: [:json],
        json_decoder: Jason,
        body_reader: {Receiver, :read_body, []}
      )

    parsed = Plug.Parsers.call(verified, opts)
    assert parsed.body_params == %{"steps" => []}
    refute Map.has_key?(parsed.private, :verified_body)
  end
end
