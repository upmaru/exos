defmodule ExOS.Git.CloneTest do
  use ExUnit.Case, async: false

  alias ExOS.Capability
  alias ExOS.Capability.Schema
  alias ExOS.Git.Clone
  alias ExOS.Workspace.Resolver

  @moduletag :tmp_dir
  @header "# v2 git bundle\n#{String.duplicate("1", 40)} refs/heads/main\n\nPACK"

  setup %{tmp_dir: tmp} do
    previous = for module <- [Resolver, Clone], do: {module, Application.fetch_env(:exos, module)}

    on_exit(fn ->
      for {module, value} <- previous do
        case value do
          {:ok, config} -> Application.put_env(:exos, module, config)
          :error -> Application.delete_env(:exos, module)
        end
      end

      File.rm_rf!(tmp)
    end)

    root = Path.join(tmp, "workspace")
    File.mkdir!(root)
    source = digest(@header)
    Application.put_env(:exos, Resolver, %{"project" => root})
    Application.put_env(:exos, Clone, %{{"vm", source} => @header})

    %{
      root: root,
      input: %{
        "profile" => "dev",
        "workspace" => "project",
        "source" => source,
        "destination" => "demo"
      }
    }
  end

  test "the searchable example is a closed, approval-gated contract", %{input: input} do
    descriptor = Clone.descriptor()
    assert Capability.valid?(descriptor)
    assert descriptor.resource_fields == ~w(profile workspace source)
    assert descriptor.approval == :required
    example = descriptor.usage |> String.split("\n") |> Enum.at(1) |> Jason.decode!()
    assert Schema.accepts?(descriptor.input_schema, example)

    for field <- ~w(url ref args config executable helper) do
      refute Schema.accepts?(descriptor.input_schema, Map.put(input, field, "other"))
    end
  end

  test "unapproved sources, mismatched bytes and invalid destinations stop before staging", ctx do
    # No package or executable binding is provided. Reaching staging would raise.
    for name <- ["", "../escape", "/tmp/repo", ".", ".git", "a/b", "demo\n", "-x", "x\0"] do
      assert {:error, :unavailable} =
               Clone.execute(%{package: %{}, target: "vm"}, %{ctx.input | "destination" => name})
    end

    for source <- [
          "ext::helper",
          "ssh://host/repo",
          "file:///repo",
          "https://host",
          String.duplicate("a", 64)
        ] do
      assert {:error, :unavailable} =
               Clone.execute(%{package: %{}, target: "vm"}, %{ctx.input | "source" => source})
    end

    Application.put_env(:exos, Clone, %{{"vm", ctx.input["source"]} => @header <> "changed"})
    refute Clone.available?("vm", ctx.input)
    refute Clone.available?("other", ctx.input)
    assert File.ls!(ctx.root) == []
  end

  if :os.type() == {:unix, :linux} do
    test "existing files, empty directories and symlinks refuse checkout before staging", ctx do
      File.write!(Path.join(ctx.root, "existing"), "keep")
      File.mkdir!(Path.join(ctx.root, "empty"))
      File.ln_s!(ctx.tmp_dir, Path.join(ctx.root, "link"))
      assert Clone.available?("vm", ctx.input)

      for name <- ~w(existing empty link) do
        assert {:error, :unavailable} =
                 Clone.execute(%{package: %{}, target: "vm"}, %{ctx.input | "destination" => name})
      end

      assert File.read!(Path.join(ctx.root, "existing")) == "keep"
      assert File.ls!(Path.join(ctx.root, "empty")) == []
    end

    test "a competing creator and a replaced root both prevent publication", ctx do
      checkout = Path.join(ctx.tmp_dir, "checkout")
      File.mkdir!(checkout)
      {:ok, %{destination: parent}} = Resolver.resolve("project", nil, "demo")
      File.mkdir!(Path.join(ctx.root, "demo"))
      assert {:error, :denied} = Resolver.publish_clone("project", "demo", parent, ctx.tmp_dir)
      File.rename!(ctx.root, ctx.root <> "-old")
      File.mkdir!(ctx.root)
      assert {:error, :denied} = Resolver.publish_clone("project", "demo", parent, ctx.tmp_dir)
      assert File.dir?(checkout)
      assert File.ls!(ctx.root) == []
    end
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
