defmodule ExOS.CapabilityNamespaceTest do
  @moduledoc "What a contract of ExOS core declares as its namespace."
  use ExUnit.Case, async: true

  alias ExOS.{Capability, GovernedFixture}
  alias ExOS.Capability.Namespace

  @read GovernedFixture.Read.descriptor()
  @write GovernedFixture.Write.descriptor()

  test "a declared field is a string of the input that selects a resource" do
    for descriptor <- [@read, @write] do
      assert Capability.valid?(descriptor)
      # None is not the same as no declaration.
      refute Capability.valid?(Map.delete(descriptor, :namespace_field))
      for field <- ["other", :project, 1, ""], do: refute(declares?(descriptor, field))
      # The contract has the input `project`.
      for field <- [nil, "name"], do: refute(declares?(descriptor, field))
    end

    # A string, but not one of the resource fields.
    site = rename(@read, "site")
    assert Capability.valid?(site)
    refute declares?(site, "name")

    refute Capability.valid?(
             put_in(site, [:input_schema, "properties", "site"], %{"type" => "integer"})
           )
  end

  test "a read can have none, but a governed write cannot" do
    assert declares?(rename(@read, "site"), nil)
    write = rename(@write, "site")
    assert Capability.valid?(write)
    refute declares?(write, nil)
  end

  test "the name fits the pattern that a policy has for names" do
    long = put_in(@read, [:input_schema, "properties", "project", "maxLength"], 300)
    accepts? = &Capability.accepts?(long, %{"project" => &1, "name" => "web"})

    for name <- ["a", "_a", "A.b-c_1", String.duplicate("a", 255)],
        do: assert({name, true} == {name, accepts?.(name)})

    for name <- ["", "-", "-a", ".a", "a/b", "a:b", "a b", "a\n", "ä", String.duplicate("a", 256)],
        do: assert({name, false} == {name, accepts?.(name)})
  end

  test "an entry gets the declared field, and nothing that cannot be a name" do
    of = &Namespace.of(%{namespace_field: &1}, &2)
    input = %{"project" => "agents", "site" => "north"}

    assert {of.("project", input), of.("site", input), of.(nil, input)} ==
             {"agents", "north", nil}

    for input <- [%{}, %{"site" => "north"}, %{"project" => "a/b"}, %{"project" => 1}, nil, []],
        do: assert(of.("project", input) == :unknown)
  end

  test "no operation of ExOS core has a namespace" do
    {:ok, modules} = :application.get_key(:exos, :modules)

    core =
      for module <- modules,
          Code.ensure_loaded?(module),
          function_exported?(module, :descriptor, 0),
          to_string(module.module_info(:compile)[:source]) =~ "/lib/exos/",
          do: module.descriptor()

    ids = for d <- core, do: d.operation_id
    for id <- ["environment.list", "git.clone", "git.version"], do: assert(id in ids)
    for d <- core, do: assert({d.operation_id, nil} == {d.operation_id, d.namespace_field})
    for d <- core, do: assert(Capability.valid?(d))
  end

  defp declares?(descriptor, field),
    do: Capability.valid?(%{descriptor | namespace_field: field})

  # The same contract with another word for the project.
  defp rename(descriptor, field) do
    schema = descriptor.input_schema
    {type, properties} = Map.pop!(schema["properties"], "project")
    schema = %{schema | "properties" => Map.put(properties, field, type)}
    schema = %{schema | "required" => [field, "name"]}
    %{descriptor | input_schema: schema, resource_fields: [field], namespace_field: field}
  end
end
