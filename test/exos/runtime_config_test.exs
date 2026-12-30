defmodule ExOS.RuntimeConfigTest do
  @moduledoc "What `config/runtime.exs` makes of the environment of the service."
  use ExUnit.Case

  alias ExOS.Policy.{Settings, Store}

  @variables ~w(EXOS_POLICY_MODE EXOS_POLICY_ISSUER EXOS_POLICY_FILE)

  setup do
    previous = Map.new(@variables, &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(previous) end)
  end

  defp policy(mode, issuer, file \\ nil) do
    System.put_env(%{
      "EXOS_POLICY_MODE" => mode,
      "EXOS_POLICY_ISSUER" => issuer,
      "EXOS_POLICY_FILE" => file
    })

    Config.Reader.read!("config/runtime.exs", env: :prod)[:exos][Store]
  end

  test "without a policy mode the store has no settings, and does not start" do
    assert policy(nil, nil) == nil
    assert Store.start_link(policy(nil, nil) || []) == :ignore
  end

  test "a mode and an issuer are valid settings, and the seed names the host" do
    for mode <- [:baseline, :standalone] do
      options = policy(Atom.to_string(mode), "macus")
      assert options == [mode: mode, issuer: "macus"]
      assert {:ok, %{mode: ^mode, issuer: "macus", target: nil}} = Settings.parse(options)
    end
  end

  test "half of them, an enrollment and an unknown mode are refused, not ignored" do
    for {mode, issuer} <- [
          {"baseline", nil},
          {nil, "macus"},
          {"baseline", ""},
          {"", "macus"},
          {"enrolled", "macus"},
          {"Baseline", "macus"},
          {"baseline", "two words"}
        ] do
      assert [_ | _] = options = policy(mode, issuer)
      assert {:error, :policy_settings_invalid} = Settings.parse(options)
    end
  end

  test "a file of the host is delivered to the store, with a report, and only from root" do
    file = "/var/lib/exos-policy/baseline.json"

    assert [mode: :baseline, issuer: "macus", file: ^file, report: "/run/exos/policy.json"] =
             options = policy("baseline", "macus", file)

    assert {:ok, %{file: ^file, report: "/run/exos/policy.json", owner: 0}} =
             Settings.parse(options)

    assert {:ok, %{file: nil, report: nil}} = Settings.parse(policy("baseline", "macus"))
  end

  test "a file without a mode, or for an enrollment, is refused, not ignored" do
    for mode <- [nil, "enrolled"] do
      options = policy(mode, "macus", "/var/lib/exos-policy/baseline.json")
      assert {:error, :policy_settings_invalid} = Settings.parse(options)
    end

    assert [_ | _] = options = policy(nil, nil, "/var/lib/exos-policy/baseline.json")
    assert {:error, :policy_settings_invalid} = Settings.parse(options)

    enrolled = [
      mode: :enrolled,
      issuer: "opsmaru",
      target: "tgt_1",
      generation: 1,
      keys: %{"k1" => <<0::15_616>>}
    ]

    assert {:ok, _} = Settings.parse(enrolled)

    assert {:error, :policy_settings_invalid} =
             Settings.parse([file: "/central.json"] ++ enrolled)
  end
end
