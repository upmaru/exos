defmodule ExOS.Providers.SchemaTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  alias ExOS.ProviderFixture
  alias ExOS.Providers.{Bundle, Contract, EnabledSet, Schema}

  defp compile!(schema) do
    {:ok, compiled} = Schema.compile(schema)
    compiled
  end

  defp nested(1), do: %{"type" => "string"}
  defp nested(depth), do: %{"not" => nested(depth - 1)}

  describe "a contract" do
    setup do
      root = ProviderFixture.directory()

      ProviderFixture.enable(root, "exos-test",
        operations: [{"thing_get", ProviderFixture.read(40)}]
      )

      {:ok, entry} = EnabledSet.entry(ProviderFixture.enabled(root), "exos-test")
      {:ok, bundle} = Bundle.load(entry)
      {:ok, contract: bundle.contracts["thing_get"]}
    end

    test "checks an input with patterns, enums and nested objects", %{contract: contract} do
      assert :ok =
               Contract.check_input(contract, %{"name" => "a", "options" => %{"kind" => "one"}})

      for input <- [
            %{},
            %{"name" => "A"},
            %{"name" => "a", "options" => %{"kind" => "three"}},
            %{"name" => "a", "more" => 1},
            "a",
            nil,
            {:not, :json},
            %{"name" => <<255>>}
          ] do
        assert {:error, :invalid_input} == Contract.check_input(contract, input)
      end
    end

    test "limits the size of an input and of a result", %{contract: contract} do
      # The JSON around the name has 11 bytes.
      assert :ok = Contract.check_input(contract, %{"name" => String.duplicate("a", 65_525)})

      assert {:error, :invalid_input} =
               Contract.check_input(contract, %{"name" => String.duplicate("a", 65_526)})

      assert :ok = Contract.check_result(contract, %{"a" => String.duplicate("a", 32)})

      assert {:error, :failed} =
               Contract.check_result(contract, %{"a" => String.duplicate("a", 33)})

      assert {:error, :failed} = Contract.check_result(contract, [])
    end
  end

  test "a schema that breaks a limit is not compiled" do
    assert {:ok, _} = Schema.compile(nested(31))
    assert :error = Schema.compile(nested(32))

    long = String.duplicate("a", 257)
    assert {:ok, _} = Schema.compile(%{"pattern" => String.duplicate("a", 256)})
    assert :error = Schema.compile(%{"pattern" => long})
    assert :error = Schema.compile(%{"patternProperties" => %{long => true}})
    # A property with that name is not a pattern.
    assert {:ok, _} = Schema.compile(%{"properties" => %{"pattern" => %{"type" => "string"}}})

    assert :error = Schema.compile(%{"description" => String.duplicate("a", 65_536)})
    assert :error = Schema.compile(%{"type" => "nothing"})
    assert :error = Schema.compile(%{"pattern" => "("})
  end

  test "a schema refers only to itself" do
    for key <- ["$ref", "$dynamicRef", "$schema", "$id"],
        uri <- ["https://example.com/a.json", "file:///etc/passwd", "other.json", "/a", ""] do
      assert {key, uri, :error} == {key, uri, Schema.compile(%{key => uri})}
      inside = %{"properties" => %{"a" => %{"items" => %{key => uri}}}}
      assert {key, uri, :error} == {key, uri, Schema.compile(inside)}
    end

    schema = compile!(%{"$ref" => "#/$defs/a", "$defs" => %{"a" => %{"type" => "string"}}})
    assert Schema.accepts?(schema, "a", 100)
    refute Schema.accepts?(schema, 1, 100)
  end

  test "a large value is refused before it is checked" do
    # Checking this one would take until the time limit.
    schema = compile!(%{"$ref" => "#/$defs/a", "$defs" => %{"a" => %{"$ref" => "#/$defs/a"}}})
    {micros, false} = :timer.tc(fn -> Schema.accepts?(schema, String.duplicate("a", 99), 100) end)
    assert micros < 500_000
  end

  test "a check ends at its limits, whatever the schema and the value" do
    slow = %{"pattern" => "^(a+)+$"}
    value = String.duplicate("a", 262_000) <> "!"

    double = fn n ->
      ref = %{"$ref" => "#/$defs/d#{n}"}
      %{"allOf" => [ref, ref]}
    end

    fan = for n <- 1..60, into: %{"d61" => true}, do: {"d#{n}", double.(n + 1)}
    loop = %{"a" => %{"allOf" => [%{"$ref" => "#/$defs/a"}, %{"$ref" => "#/$defs/a"}]}}

    for {schema, value} <- [
          {slow, value},
          {%{"items" => slow}, List.duplicate(String.duplicate("a", 40) <> "!", 5_000)},
          {%{"items" => %{"not" => slow}},
           List.duplicate(String.duplicate("a", 40) <> "!", 5_000)},
          {%{"$ref" => "#/$defs/d1", "$defs" => fan}, 1},
          {%{"$ref" => "#/$defs/a", "$defs" => loop}, 1}
        ] do
      schema = compile!(schema)
      {micros, accepted} = :timer.tc(fn -> Schema.accepts?(schema, value, 300_000) end)
      refute accepted
      assert micros < 3_000_000
    end

    refute_received _
  end

  test "a failed check says nothing about the value" do
    schema = compile!(%{"type" => "object", "properties" => %{"a" => %{"pattern" => "^(a+)+$"}}})
    secret = String.duplicate("a", 40) <> "-secret"

    log =
      capture_log(fn ->
        for value <- [secret, %{"a" => secret}, %{secret => {1}}, [secret | 1]],
            do: refute(Schema.accepts?(schema, value, 1_000))

        # The runtime logs a crash from another process, a moment later.
        Process.sleep(100)
      end)

    refute log =~ "secret"
    # The last value makes the encoder crash. Such a report could hold any value.
    refute log =~ "Jason"
  end
end
