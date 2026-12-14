defmodule ExOS.Process.Program do
  @moduledoc """
  Builds a capability from a trusted, fixed argument template. The host pins
  the installation under the binding module's application configuration.
  The caller and the approver both need the exact workspace and binary digest.
  """

  alias ExOS.Capability.Schema
  alias ExOS.Workspace.Resolver

  @fields %{
    "workspace" => %{"type" => "string", "maxLength" => 128},
    "sha256" => %{"type" => "string", "maxLength" => 64},
    "directory" => %{"type" => "string", "maxLength" => 4095}
  }

  defmacro __using__(opts) do
    quote do
      @behaviour ExOS.Capability
      @program Map.new(unquote(opts))

      @impl true
      def descriptor, do: unquote(__MODULE__).descriptor(@program)

      @impl true
      def execute(_context, input) do
        unquote(__MODULE__).execute(@program, Application.get_env(:exos, __MODULE__), input)
      end
    end
  end

  @doc false
  def descriptor(%{operation: id, executable: name, argv: argv} = program)
      when map_size(program) == 3 and name in ["echo", "exos-argv"] and length(argv) <= 8 do
    fields = Enum.reduce(argv, @fields, &add_field/2)

    order =
      Enum.map_join(argv, " ", fn
        {:fixed, word} -> inspect(word)
        {_, field} -> "<#{field}>"
      end)

    %{
      operation_id: id,
      contract_version: "1",
      description: "Run the approved #{name} program in a workspace directory.",
      usage:
        "Supply the granted workspace and lowercase SHA-256, a relative directory (. for root), " <>
          "and the named operands. Argument order is #{order}. " <>
          "Use nonnegative integers. Text cannot start with - or contain NUL. " <>
          "Requires single-use approval. Returns successful stdout as Base64 (at most 3072 bytes).",
      input_schema: schema(fields),
      result_schema: schema(%{"stdout_base64" => %{"type" => "string", "maxLength" => 4096}}),
      resource_fields: ["workspace", "sha256"],
      permissions: [id],
      effects: :destructive,
      idempotent: false,
      failure_codes: [:unavailable, :not_found, :failed],
      approval: :required,
      rollback: :unsupported
    }
  end

  defp schema(fields) do
    %{
      "type" => "object",
      "properties" => fields,
      "required" => Enum.sort(Map.keys(fields)),
      "additionalProperties" => false
    }
  end

  defp add_field({:fixed, value}, fields) when byte_size(value) <= 255 do
    if String.contains?(value, <<0>>), do: raise(ArgumentError)
    fields
  end

  defp add_field({:literal, key}, fields) when not is_map_key(fields, key),
    do: Map.put(fields, key, %{"type" => "string", "maxLength" => 255})

  defp add_field({:integer, key}, fields) when not is_map_key(fields, key),
    do: Map.put(fields, key, %{"type" => "integer"})

  @doc false
  def execute(program, %{path: "/" <> _ = path, sha256: sha} = pin, %{"sha256" => sha} = input)
      when map_size(pin) == 2 and byte_size(sha) == 64 do
    with true <- Schema.accepts?(descriptor(program).input_schema, input),
         false <- String.contains?(path, <<0>>),
         true <- Path.basename(path) == program.executable and Path.expand(path) == path,
         {:ok, digest} <- Base.decode16(sha, case: :lower),
         {:ok, argv} <- arguments(program.argv, input),
         payload = IO.iodata_to_binary([digest, path, 0, argv]),
         {:ok, bytes} <- Resolver.run_program(input["workspace"], input["directory"], payload) do
      {:ok, %{"stdout_base64" => Base.encode64(bytes)}}
    else
      {:error, code} when code in [:not_found, :failed] -> {:error, code}
      _ -> {:error, :unavailable}
    end
  end

  def execute(_, _, _), do: {:error, :unavailable}

  defp arguments(template, input) do
    Enum.reduce_while(template, {:ok, []}, fn item, {:ok, acc} ->
      case argument(item, input) do
        nil -> {:halt, :error}
        value -> {:cont, {:ok, [acc, value, 0]}}
      end
    end)
  end

  defp argument({:fixed, value}, _), do: value

  defp argument({:integer, key}, input) do
    if input[key] >= 0, do: Integer.to_string(input[key])
  end

  defp argument({:literal, key}, input) do
    value = input[key]
    unless String.starts_with?(value, "-") or String.contains?(value, <<0>>), do: value
  end
end
