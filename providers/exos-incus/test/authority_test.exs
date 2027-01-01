defmodule ExOS.Incus.AuthorityTest do
  use ExUnit.Case, async: true
  import ExOS.Incus.Fixture
  alias ExOS.Incus.Application, as: Provider
  alias ExOS.Incus.ScriptedIncus, as: Incus
  alias ExOS.ProviderKit.Fixture

  # Each is a setup that must not work, as a change of a setup that does.
  @cases [
    {"an unrestricted certificate", [:certificates, "provider", "restricted"], false,
     "unrestricted_credential"},
    {"a metrics certificate", [:certificates, "provider", "type"], "metrics",
     "unrestricted_credential"},
    {"a certificate that Incus does not list", [:certificates, "provider"], nil,
     "authority_unverified"},
    {"access that is not by certificate", [:server, "auth_user_method"], "unix",
     "authority_unverified"},
    {"a certificate for other projects", [:certificates, "provider", "projects"], ["other"],
     "project_not_allowed"},
    {"a certificate without projects", [:certificates, "provider", "projects"], nil,
     "project_not_allowed"},
    {"a project that is not restricted", [:projects, "agents", "config"], %{},
     "unrestricted_project"},
    {"a project that says it is not restricted", [:projects, "agents", "config"],
     %{"restricted" => "false"}, "unrestricted_project"}
  ]

  defp name, do: %{"name" => "web"}

  for {name, path, value, kind} <- @cases do
    test "#{name} gets no plan and no read, and spends an admitted step without a write" do
      incus = Incus.start()
      provider = provider(incus)
      admitted = admitted(provider)
      Incus.change(incus, unquote(path), unquote(Macro.escape(value)))

      assert {422, _, %{"error" => %{"refusal" => %{"kind" => unquote(kind)}}}} = plan(provider)

      for {operation, input} <- [{"list", %{}}, {"get", name()}, {"state_get", name()}] do
        answer = read(provider, operation, Map.put(input, "project", "agents"))
        assert {422, _, %{"error" => %{"kind" => "read_refused", "refusal" => refusal}}} = answer
        assert refusal["kind"] == unquote(kind)
      end

      assert {200, _, %{"receipt" => receipt}} = submit(provider, admitted)
      assert %{"stage" => "not_submitted", "error" => %{"kind" => unquote(kind)}} = receipt
      assert Incus.writes(incus) == []
      refute Enum.any?(Incus.requests(incus), &(elem(&1, 1) =~ "/instances"))

      # A setup that is repaired afterwards does not revive the step.
      Incus.change(incus, unquote(path), Incus.default(unquote(path)))
      assert {200, _, %{"receipt" => ^receipt}} = submit(provider, admitted)
      assert Incus.writes(incus) == []
    end
  end

  test "a project is restricted with every value that Incus takes for true" do
    for value <- ["true", "1", "yes", "on", "True", "YES"] do
      incus = Incus.start()
      Incus.change(incus, [:projects, "agents", "config"], %{"restricted" => value})
      assert {200, _, %{"plan" => %{"project" => "agents"}}} = plan(provider(incus))
    end
  end

  test "a plan without a project needs authority over the default project" do
    incus = Incus.start()
    input = Map.delete(input(), "project")
    assert {422, _, %{"error" => %{"refusal" => refusal}}} = plan(provider(incus), input)
    assert refusal["kind"] == "project_not_allowed"

    Incus.change(incus, [:certificates, "provider", "projects"], ["default"])
    Incus.change(incus, [:projects, "default", "config"], %{"restricted" => "true"})
    assert {200, _, %{"plan" => %{"project" => "default"}}} = plan(provider(incus), input)
  end

  for {name, overrides, status, kind} <- [
        {"another operation", %{"operation_id" => "incus_instance_delete"}, 404,
         "unknown_operation"},
        {"another contract version", %{"contract_version" => "2"}, 409, "unsupported_contract"},
        {"another generation", %{"generation" => "8"}, 409, "binding_mismatch"}
      ] do
    test "#{name} is refused before Incus is asked" do
      incus = Incus.start()
      provider = provider(incus)
      {submission, digest} = admitted(provider)
      asked = Incus.requests(incus)
      overrides = unquote(Macro.escape(overrides))

      for answer <- [
            plan(provider, input(), overrides),
            submit(provider, {Map.merge(submission, overrides), digest})
          ] do
        assert {unquote(status), _, %{"error" => %{"kind" => unquote(kind)}}} = answer
      end

      assert Incus.requests(incus) == asked
    end
  end

  test "a restricted setting needs the admission of ExOS for exactly that setting" do
    input =
      input(%{
        "config" => %{"security.privileged" => "true"},
        "devices" => %{"etc" => %{"type" => "disk", "source" => "/etc", "path" => "/mnt"}}
      })

    config = %{"kind" => "config", "name" => "security.privileged"}
    device = %{"kind" => "device", "name" => "etc"}

    for {admission, stage, writes} <- [
          {[], "not_submitted", 0},
          {[config], "not_submitted", 0},
          {[device], "not_submitted", 0},
          {[config, device], "accepted", 1}
        ] do
      incus = Incus.start()
      provider = provider(incus)
      admitted = admitted(provider, input, %{"restricted" => admission})
      assert {200, _, %{"receipt" => receipt}} = submit(provider, admitted)
      assert receipt["stage"] == stage
      if writes == 0, do: assert(receipt["error"]["kind"] == "restricted_input")
      assert length(Incus.writes(incus)) == writes
    end
  end

  test "a server with another certificate gets no request" do
    incus = Incus.start()
    Incus.name(incus, %{"fingerprint" => String.duplicate("0", 64)})
    provider = provider(incus)
    assert {422, _, %{"error" => %{"refusal" => refusal}}} = plan(provider)
    assert refusal["kind"] == "incus_unavailable"
    assert Incus.requests(incus) == []
  end

  test "the provider does not start with the Unix socket or without a setting" do
    incus = Incus.start()

    # The message names the setting and shows no other.
    assert_raise ArgumentError, "EXOS_PROVIDER_PEERS is not set", fn ->
      Provider.options(incus.env)
    end

    for url <- [
          "/var/lib/incus/unix.socket",
          "unix:///var/lib/incus/unix.socket",
          "http://localhost"
        ] do
      Incus.name(incus, %{"url" => url})
      assert_raise ArgumentError, ~r/HTTPS/, fn -> provider(incus) end
    end

    file = Path.join(incus.env["CREDENTIALS_DIRECTORY"], "incus.json")

    for text <- [
          "",
          "[]",
          ~s({"url":"https://localhost:1"}),
          ~s({"url":"https://localhost:1","fingerprint":""}),
          ~s({"url":"https://localhost:1","fingerprint":"0"})
        ] do
      File.write!(file, text)
      assert_raise ArgumentError, fn -> provider(incus) end
    end

    File.rm!(file)
    assert_raise ArgumentError, ~r/incus.json/, fn -> provider(incus) end
  end

  test "a caller that is not listed reaches neither the provider nor Incus" do
    incus = Incus.start()
    provider = provider(incus, env: %{"EXOS_PROVIDER_PEERS" => "#{Fixture.uid() + 1}"})

    ExUnit.CaptureLog.capture_log(fn ->
      assert {403, _, %{"error" => %{"kind" => "peer_refused"}}} = plan(provider)
    end)

    assert Incus.requests(incus) == []
  end
end
