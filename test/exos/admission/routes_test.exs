defmodule ExOS.Admission.RoutesTest do
  use ExUnit.Case, async: true

  alias ExOS.Admission.Routes

  @domain "macus.internal"

  test "provider hosts require their scope" do
    assert Routes.classify("incus.macus.internal", "/1.0/instances", @domain) ==
             {:ok, {:provider, "incus", "incus.native"}}

    assert Routes.classify("docker.macus.internal:443", "/containers/json", @domain) ==
             {:ok, {:provider, "docker", "docker.engine"}}
  end

  test "the apex serves ExOS contexts only" do
    assert Routes.classify("macus.internal", "/catalog/search", @domain) ==
             {:ok, {:context, "catalog"}}

    assert Routes.classify("macus.internal", "/executions?after=3", @domain) ==
             {:ok, {:context, "executions"}}

    assert Routes.classify("macus.internal", "/socket/websocket", @domain) ==
             {:ok, {:context, "socket"}}

    for path <- ["/1.0/instances", "/containers/json", "/admission", "/", "/catalogue"] do
      assert Routes.classify("macus.internal", path, @domain) == {:error, :unknown_route}, path
    end
  end

  test "other hosts are not routed" do
    for host <- [
          "preview.macus.internal",
          "incus.other.internal",
          "evil.example",
          "xmacus.internal"
        ] do
      assert Routes.classify(host, "/catalog", @domain) == {:error, :host_not_routed}, host
    end
  end
end
