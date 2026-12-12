defmodule ExOS.Assertion.HeadersTest do
  use ExUnit.Case, async: true

  alias ExOS.Assertion
  alias ExOS.Assertion.Headers

  test "covers the fixed names and the Incus and Docker prefixes" do
    for name <-
          ~w(content-type content-encoding if-match range upgrade x-registry-auth x-incus-mode x-docker-expose-session-uuid) do
      assert Headers.covered?(name), name
    end

    for name <-
          ~w(content-length transfer-encoding authorization cookie user-agent x-forwarded-for exos-assertion host) do
      refute Headers.covered?(name), name
    end
  end

  test "lowercases names, trims values, keeps value order and sorts names" do
    headers = [
      {"X-Incus-Mode", " 0644\t"},
      {"Content-Type", "application/json"},
      {"user-agent", "docker"},
      {"if-match", "\"a\""},
      {"If-Match", "\"b\""}
    ]

    assert Headers.canonical(headers) ==
             "content-type:application/json\nif-match:\"a\",\"b\"\nx-incus-mode:0644\n"
  end

  test "digests the empty set as the empty string" do
    assert Headers.sha256([{"user-agent", "curl"}]) == Assertion.empty_sha256()
  end

  test "uncovered headers and name case do not change the digest" do
    signed = [{"content-type", "application/json"}]
    forwarded = [{"Content-Type", "application/json"}, {"x-forwarded-for", "10.0.0.1"}]
    assert Headers.sha256(signed) == Headers.sha256(forwarded)
  end
end
