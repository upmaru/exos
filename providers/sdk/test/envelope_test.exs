defmodule ExOS.ProviderKit.EnvelopeTest do
  use ExUnit.Case, async: true
  import ExOS.ProviderKit.Fixture
  alias ExOS.ProviderKit.Receipts

  setup do
    %{provider: provider()}
  end

  # Every route, with a body that would otherwise be answered.
  defp routes(provider) do
    {submission, digest} = admitted(provider)
    assert_received {:prepare, _}

    [
      {"GET", "/provider/health", nil, nil},
      {"GET", "/provider/manifest", nil, nil},
      {"GET", "/provider/receipts/any", nil, nil},
      {"GET", "/provider/observe", nil, nil},
      {"POST", "/provider/plans", plan_body(), nil},
      {"POST", "/provider/reads", plan_body(%{"operation_id" => "thing_get"}), nil},
      {"POST", "/provider/submissions", submission, digest}
    ]
  end

  for {name, headers, status, kind} <- [
        {"another protocol version", [{"exos-protocol", "exos-provider/2"}], 400,
         "unsupported_protocol"},
        {"no protocol version", [{"exos-protocol", nil}], 400, "unsupported_protocol"},
        {"no request ID", [{"exos-request-id", nil}], 400, "invalid_request_id"},
        {"a malformed request ID", [{"exos-request-id", "a b"}], 400, "invalid_request_id"},
        {"no deadline", [{"exos-deadline", nil}], 400, "missing_deadline"},
        {"an expired deadline", [{"exos-deadline", "1"}], 504, "deadline_exceeded"},
        {"a malformed deadline", [{"exos-deadline", "soon"}], 400, "invalid_deadline"},
        {"a deadline in microseconds", [{"exos-deadline", "1900000000000000"}], 400,
         "invalid_deadline"}
      ] do
    test "every route refuses #{name} and performs no work", %{provider: provider} do
      for {method, path, body, digest} <- routes(provider) do
        headers = envelope([{"exos-plan-digest", digest} | unquote(headers)])

        assert {unquote(status), sent, %{"error" => error}} =
                 request(provider.socket, method, path, headers, body)

        assert error["kind"] == unquote(kind), path
        assert sent["exos-protocol"] == "exos-provider/1"
      end

      refute_received {_, _}
      assert {404, _, _} = receipt(provider, Receipts.id("exec-1", "step-1"))
    end
  end

  test "an unknown version is told which versions work", %{provider: provider} do
    headers = envelope([{"exos-protocol", "exos-provider/2"}])

    assert {400, _, %{"error" => %{"supported" => ["exos-provider/1"]}}} =
             request(provider.socket, "GET", "/provider/manifest", headers)
  end

  test "the answer names the request", %{provider: provider} do
    headers = envelope([{"exos-request-id", "request-42"}])

    assert {200, %{"exos-request-id" => "request-42"}, _} =
             request(provider.socket, "GET", "/provider/health", headers)
  end
end
