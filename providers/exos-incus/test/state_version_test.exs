defmodule ExOS.Incus.StateVersionTest do
  use ExUnit.Case, async: true

  import ExOS.Incus.Fixture, only: [provider: 1]

  alias ExOS.Incus.ScriptedIncus, as: Incus
  alias ExOS.StateVersion

  test "the state of a first start has the recorded format" do
    provider = provider(Incus.start())
    :ok = stop_supervised(provider.name)
    StateVersion.check("state.json", StateVersion.databases(provider.directory))
  end
end
