defmodule ExOS.ProviderKit.AdmissionPathsTest do
  @moduledoc """
  Core refuses to admit a path that a provider's listener would answer with the provider
  protocol. This compares core's own rule with the handler that Cowboy picks here.
  """
  use ExUnit.Case, async: false
  import ExOS.ProviderKit.Fixture
  alias ExOS.ProviderKit.Observer

  @routes Path.expand("../../../lib/exos/admission/routes.ex", __DIR__)
  @segments ["", ".", "..", "info", "provider", "observe", "%70rovider", "%2e%2e"] ++
              ["provider%2Fobserve", "%2Fprovider"]

  # Core is another Mix project. This rule needs nothing else from it, so the warning
  # about a module that is missing here does not matter.
  setup_all do
    {[{routes, _}], _} = Code.with_diagnostics(fn -> Code.compile_file(@routes) end)
    {:ok, routes: routes}
  end

  defp refused?(routes, path),
    do: routes.classify("docker.macus.internal", path, "macus.internal") != admitted()

  defp admitted, do: {:ok, {:provider, "docker", "docker.engine"}}

  defp protocol?(dispatch, path) do
    {:ok, _, %{handler: handler}} =
      :cowboy_router.execute(%{host: "docker.macus.internal", path: path}, %{dispatch: dispatch})

    handler in [Observer, Plug.Cowboy.Handler]
  end

  defp paths(0), do: [""]
  defp paths(n), do: for(path <- paths(n - 1), segment <- @segments, do: path <> "/" <> segment)

  test "core admits no path that Cowboy gives to the provider protocol", %{routes: routes} do
    name = make_ref()
    listener(name: name)
    %{cowboy: %{env: %{dispatch: dispatch}}} = :ranch.get_protocol_options(name)

    paths = Enum.flat_map(1..5, &paths/1)
    protocol = Enum.filter(paths, &protocol?(dispatch, &1))

    assert "/info/../provider/observe" in protocol
    assert "/%70rovider/observe" in protocol
    assert Enum.reject(protocol, &refused?(routes, &1)) == []
  end

  test "the listener answers as that comparison says", %{routes: routes} do
    socket = listener([])

    # Every answer of the provider protocol names it, also an error.
    for {path, protocol?} <- [
          {"/provider/health", true},
          {"/%70rovider/health", true},
          {"/info/../provider/health", true},
          {"/info/%2e%2e/provider/health", true},
          {"/info//../provider/health", false},
          {"/provider%2Fhealth", false},
          {"/info%2F..%2Fprovider/health", false}
        ] do
      {_, headers, _} = request(socket, "GET", path)
      assert {path, Map.has_key?(headers, "exos-protocol")} == {path, protocol?}
      if protocol?, do: assert(refused?(routes, path))
    end
  end
end
