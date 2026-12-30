defmodule ExOS.Process.Program do
  @moduledoc """
  Builds a capability from a trusted, fixed argument template. The host pins
  the installation under the binding module's application configuration.
  The caller and the approver both need the exact workspace and binary digest.
  """

  alias ExOS.Capability.Schema
  alias ExOS.Process.Session
  alias ExOS.Workspace.Resolver

  @reasons %{
    0 => "exited",
    1 => "signalled",
    2 => "timeout",
    3 => "cpu_limit",
    4 => "file_size_limit"
  }
  @stream %{"type" => "string", "maxLength" => 4096}
  @result %{
    "stdout_base64" => @stream,
    "stderr_base64" => @stream,
    "stdout_truncated" => %{"type" => "boolean"},
    "stderr_truncated" => %{"type" => "boolean"},
    "exit_status" => %{"type" => "integer"},
    "signal" => %{"type" => "integer"},
    "reason" => %{"type" => "string", "maxLength" => 16}
  }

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
      def execute(context, input) do
        unquote(__MODULE__).execute(
          @program,
          Application.get_env(:exos, __MODULE__),
          input,
          context
        )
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
      contract_version: "2",
      description: "Run the approved #{name} program in a workspace directory.",
      usage:
        "Supply the granted workspace and lowercase SHA-256, a relative directory (. for root), " <>
          "and the named operands. Argument order is #{order}. " <>
          "Use nonnegative integers. Text cannot start with - or contain NUL. " <>
          "Requires single-use approval. Limits are 2 s elapsed, 1 s CPU (2 s hard), 128 MiB address space, " <>
          "64 file descriptors and 1 MiB per file. Returns up to 3072 bytes per stream as Base64. " <>
          "Check reason and exit_status (0 for success, -1 for signal termination).",
      input_schema: schema(fields),
      result_schema: schema(@result),
      resource_fields: ["workspace", "sha256"],
      namespace_field: nil,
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
  def execute(
        program,
        %{path: "/" <> _ = path, sha256: sha} = pin,
        %{"sha256" => sha} = input,
        context
      )
      when map_size(pin) == 2 and byte_size(sha) == 64 do
    with true <- Schema.accepts?(descriptor(program).input_schema, input),
         false <- String.contains?(path, <<0>>),
         true <- Path.basename(path) == program.executable and Path.expand(path) == path,
         {:ok, digest} <- Base.decode16(sha, case: :lower),
         {:ok, argv} <- arguments(program.argv, input),
         payload = IO.iodata_to_binary([digest, path, 0, argv]),
         {:ok, bytes} <-
           Resolver.run_program(
             input["workspace"],
             input["directory"],
             payload,
             &Session.watch(&1, context, input)
           ) do
      decode_result(bytes)
    else
      {:error, code} when code in [:not_found, :failed] -> {:error, code}
      _ -> {:error, :unavailable}
    end
  end

  def execute(_, _, _, _), do: {:error, :unavailable}

  # The helper frames the two binary prefixes separately from the wait status.
  @doc false
  def decode_result(
        <<reason, code, signal, flags, size::16, out::binary-size(size), err::binary>>
      )
      when is_map_key(@reasons, reason) and flags in 0..3 and signal in 0..64 and
             (signal == 0 or code == 0) and size <= 3072 and
             byte_size(err) <= 3072 do
    {:ok,
     %{
       "reason" => Map.fetch!(@reasons, reason),
       "exit_status" => if(signal == 0, do: code, else: -1),
       "signal" => signal,
       "stdout_truncated" => flags in [1, 3],
       "stderr_truncated" => flags in [2, 3],
       "stdout_base64" => Base.encode64(out),
       "stderr_base64" => Base.encode64(err)
     }}
  end

  def decode_result(_), do: {:error, :failed}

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
