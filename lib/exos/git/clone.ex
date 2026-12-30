defmodule ExOS.Git.Clone do
  @moduledoc """
  Checkout of one operator-reviewed, self-contained Git bundle. The SHA-256
  source ID binds the grant and approval to the exact bytes available locally.
  """

  @behaviour ExOS.Capability

  alias ExOS.Package
  alias ExOS.Workspace.Resolver

  @impl true
  def descriptor do
    %{
      operation_id: "git.clone",
      contract_version: "1",
      description: "Clone an approved offline Git repository into a new workspace directory.",
      usage: """
      Use the operator-supplied bundle SHA-256 as source. Example:
      {"profile":"dev","workspace":"project","source":"#{String.duplicate("a", 64)}","destination":"demo"}
      Replace the example digest with your granted source. Choose one new top-level name
      starting with a letter or digit and containing only letters, digits, dots, _ or -.
      Preview and obtain single-use approval for the exact input. Returns the checked-out
      main revision and destination. Verify demo/README.md with workspace.read if granted.
      """,
      input_schema:
        schema(%{"profile" => 128, "workspace" => 128, "source" => 64, "destination" => 128}),
      result_schema: schema(%{"revision" => 40, "destination" => 128}),
      resource_fields: ~w(profile workspace source),
      namespace_field: nil,
      permissions: ["git.clone"],
      effects: :destructive,
      approval: :required,
      idempotent: false,
      rollback: :unsupported,
      failure_codes: [:unavailable, :failed]
    }
  end

  defp schema(fields) do
    %{
      "type" => "object",
      "properties" => Map.new(fields, fn {name, max} -> {name, Package.string(max)} end),
      "required" => Enum.sort(Map.keys(fields)),
      "additionalProperties" => false
    }
  end

  @doc false
  def available?(target, resources) do
    :os.type() == {:unix, :linux} and match?({:ok, _, _}, source(target, resources))
  end

  # The host loads small vetted bundles directly. No caller-selected filesystem
  # path, remote, ref, URL rewriting or helper protocol reaches Git.
  defp source(target, %{"source" => id}) when byte_size(id) == 64 do
    key = {target, id}

    with %{^key => bytes} when byte_size(bytes) <= 1_048_576 <-
           Application.get_env(:exos, __MODULE__, %{}),
         {:ok, digest} <- Base.decode16(id, case: :lower),
         ^digest <- :crypto.hash(:sha256, bytes),
         <<"# v2 git bundle\n", revision::binary-size(40), " refs/heads/main\n\nPACK", _::binary>> <-
           bytes,
         {:ok, _} <- Base.decode16(revision, case: :lower) do
      {:ok, bytes, revision}
    else
      _ -> :error
    end
  end

  defp source(_, _), do: :error

  @impl true
  def execute(
        %{package: package, target: target} = context,
        %{"workspace" => workspace, "destination" => name} = input
      ) do
    with true <- Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z/, name),
         {:ok, bytes, revision} <- source(target, input),
         {:ok, %{destination: %{kind: :missing} = parent}} <-
           Resolver.resolve(workspace, nil, name),
         stage = Path.join(package.root, "clone-" <> context.correlation_id),
         :ok <- File.mkdir(stage) do
      try do
        with :ok <- checkout(stage, package.executable, bytes, revision),
             true <- context.current?.() do
          publish(workspace, name, parent, stage, revision)
        else
          _ -> {:error, :unavailable}
        end
      after
        File.rm_rf(stage)
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  defp checkout(stage, executable, bytes, revision) do
    git = Path.join(stage, "checkout/.git")
    head = revision <> "\n"

    with :ok <- File.write(Path.join(stage, "source.bundle"), bytes, [:exclusive]),
         {:ok, <<0, 0, 0, _::binary>>} <- Resolver.clone_bundle(stage, executable),
         {:ok, ^head} <- File.read(Path.join(git, "HEAD")) do
      # Discard the private staging URL before the repository becomes visible.
      File.write(Path.join(git, "config"), "[core]\n\tbare = false\n\tsymlinks = false\n")
    else
      _ -> :error
    end
  end

  defp publish(workspace, name, parent, stage, revision) do
    case Resolver.publish_clone(workspace, name, parent, stage) do
      {:ok, "ok"} -> {:ok, %{"revision" => revision, "destination" => name}}
      {:error, :failed} -> {:error, :failed}
      _ -> {:error, :unavailable}
    end
  end
end
