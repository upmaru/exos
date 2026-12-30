defmodule ExOS.Workspace do
  @moduledoc """
  Opt-in workspace capabilities. Register only the desired modules on a Linux
  host with dedicated workspace roots. All mutations require a local approval.
  """

  alias ExOS.Workspace.Resolver

  @string %{"type" => "string", "maxLength" => 4096}
  @mode %{"type" => "string", "maxLength" => 4}
  @integer %{"type" => "integer"}
  @boolean %{"type" => "boolean"}
  @names %{
    "type" => "array",
    "maxItems" => 32,
    "items" => %{"type" => "string", "maxLength" => 255}
  }
  @path %{"type" => "string", "maxLength" => 4095}
  @endpoints %{"path" => @path, "destination" => @path}
  @common %{
    "workspace" => %{"type" => "string", "maxLength" => 128},
    "path" => @path
  }

  @operations [
    {ExOS.Workspace.List, :list, ?L, "List up to 32 names in a workspace directory.",
     "Use . for the root. A truncated result omits additional names.", %{},
     %{"entries" => @names, "truncated" => @boolean}},
    {ExOS.Workspace.Read, :read, ?R, "Read a workspace file as Base64.",
     "Requires a regular file of at most 3072 bytes.", %{}, %{"content_base64" => @string}},
    {ExOS.Workspace.Download, :download, ?B, "Read a bounded byte range of a workspace file.",
     "Supply a zero-based offset and a limit of 1 to 3072 bytes. Decode content_base64 and continue at next_offset until eof.",
     %{"offset" => @integer, "limit" => @integer},
     %{
       "content_base64" => @string,
       "next_offset" => @integer,
       "eof" => @boolean,
       "truncated" => @boolean
     }},
    {ExOS.Workspace.Metadata, :metadata, ?S, "Inspect a workspace file or directory.",
     "Use . for the root. Mode is four octal digits. Size is in bytes.", %{},
     %{"type" => %{"type" => "string", "maxLength" => 9}, "mode" => @mode, "bytes" => @integer}},
    {ExOS.Workspace.Search, :search, ?F, "Find literal text in a workspace file.",
     "Supply a nonempty query of up to 255 UTF-8 bytes. Search the first 3072 bytes. Returns up to 32 non-overlapping zero-based byte offsets and a truncation flag.",
     %{"query" => %{"type" => "string", "maxLength" => 255}},
     %{
       "path" => @path,
       "offsets" => %{"type" => "array", "maxItems" => 32, "items" => @integer},
       "truncated" => @boolean
     }},
    {ExOS.Workspace.Copy, :copy, ?P, "Copy a regular file within a workspace.",
     "Use path for the source (up to 3072 bytes) and destination for a new relative name. The parent must exist.",
     %{"destination" => @path}, @endpoints},
    {ExOS.Workspace.Move, :move, ?M, "Move a regular file within a workspace.",
     "Use path for the source and destination for a new relative name. The parent must exist.",
     %{"destination" => @path}, @endpoints},
    {ExOS.Workspace.Delete, :delete, ?X, "Delete one regular file from a workspace.",
     "Preview the exact path before approval. Directories and links are refused.", %{},
     %{"path" => @path, "deleted" => @boolean}},
    {ExOS.Workspace.Write, :write, ?W, "Create or overwrite a regular workspace file.",
     "Supply at most 3072 bytes as standard padded Base64. Existing contents are replaced.",
     %{"content_base64" => @string}, %{"bytes" => @integer}},
    {ExOS.Workspace.Mkdir, :mkdir, ?D, "Create one workspace directory.",
     "The parent must exist and the final name must be absent.", %{}, %{"created" => @boolean}},
    {ExOS.Workspace.Chmod, :chmod, ?C, "Change owner permissions on a workspace object.",
     "Allowed modes are 0400 or 0600 for files and 0500 or 0700 for directories.",
     %{"mode" => @mode}, %{"mode" => @mode}}
  ]

  def modules, do: [ExOS.Workspace.Upload | Enum.map(@operations, &elem(&1, 0))]

  for {module, action, op, description, usage, extra, result} <- @operations do
    defmodule module do
      @moduledoc false
      @behaviour ExOS.Capability

      @operation {action, description, usage, extra, result}
      @opcode op

      @impl true
      def descriptor, do: ExOS.Workspace.descriptor(@operation)

      @impl true
      def execute(_context, input), do: ExOS.Workspace.execute(@opcode, input)
    end
  end

  @doc false
  def descriptor({action, description, usage, extra, result}) do
    id = "workspace.#{action}"
    read? = action in [:list, :read, :download, :metadata, :search]
    approval = if read?, do: "", else: " Requires single-use approval for the exact input."

    %{
      operation_id: id,
      contract_version: "1",
      description: description,
      usage: "Supply a workspace ID and relative path without symlinks. " <> usage <> approval,
      input_schema: schema(Map.merge(@common, extra)),
      result_schema: schema(result),
      resource_fields: ["workspace"],
      namespace_field: nil,
      permissions: [id],
      effects: if(read?, do: :read_only, else: :destructive),
      idempotent: read?,
      failure_codes: [:not_found, :unavailable, :limit_exceeded, :failed],
      approval: if(read?, do: :none, else: :required),
      rollback: if(read?, do: :not_applicable, else: :unsupported)
    }
  end

  defp schema(properties) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => Enum.sort(Map.keys(properties)),
      "additionalProperties" => false
    }
  end

  @doc false
  def execute(op, %{"workspace" => id, "path" => path} = input) do
    with {:ok, data} <- payload(op, input),
         {:ok, reply} <- Resolver.operate(id, path, op, data) do
      decode(op, reply, input, data)
    else
      {:error, reason} when reason in [:denied, :invalid_path] -> {:error, :unavailable}
      error -> error
    end
  end

  defp payload(?B, %{"offset" => offset, "limit" => limit})
       when offset >= 0 and limit in 1..3072 and offset + limit <= 9_007_199_254_740_991,
       do: {:ok, <<offset::64, limit::16>>}

  defp payload(?B, _), do: {:error, :limit_exceeded}

  defp payload(?W, %{"content_base64" => text}) do
    with {:ok, bytes} <- Base.decode64(text),
         ^text <- Base.encode64(bytes) do
      {:ok, bytes}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp payload(op, %{"destination" => destination}) when op in [?P, ?M], do: {:ok, destination}
  defp payload(?F, %{"query" => query}) when byte_size(query) in 1..255, do: {:ok, query}
  defp payload(?F, _), do: {:error, :unavailable}
  defp payload(?C, %{"mode" => mode}), do: {:ok, mode}
  defp payload(_, _), do: {:ok, ""}

  defp decode(?B, <<more, bytes::binary>>, input, _) when more in [0, 1] do
    {:ok,
     %{
       "content_base64" => Base.encode64(bytes),
       "next_offset" => input["offset"] + byte_size(bytes),
       "eof" => more == 0,
       "truncated" => more == 1
     }}
  end

  defp decode(op, "ok", input, _) when op in [?P, ?M],
    do: {:ok, Map.take(input, ["path", "destination"])}

  defp decode(?X, "ok", input, _), do: {:ok, %{"path" => input["path"], "deleted" => true}}

  defp decode(?F, <<flag, hits::binary>>, input, _)
       when flag in [0, 1] and rem(byte_size(hits), 2) == 0 do
    offsets = for <<offset::16 <- hits>>, do: offset
    {:ok, %{"path" => input["path"], "offsets" => offsets, "truncated" => flag == 1}}
  end

  defp decode(op, reply, _, data), do: decode(op, reply, data)

  defp decode(?L, <<truncated, names::binary>>, _) do
    entries = :binary.split(names, <<0>>, [:global, :trim])

    if Enum.all?(entries, &String.valid?/1) do
      {:ok, %{"entries" => Enum.sort(entries), "truncated" => truncated == 1}}
    else
      {:error, :unavailable}
    end
  end

  defp decode(?S, <<kind, mode::16, bytes::64>>, _) when kind in [1, 2] do
    type = if kind == 1, do: "regular", else: "directory"
    octal = mode |> Integer.to_string(8) |> String.pad_leading(4, "0")
    {:ok, %{"type" => type, "mode" => octal, "bytes" => bytes}}
  end

  defp decode(?R, bytes, _), do: {:ok, %{"content_base64" => Base.encode64(bytes)}}
  defp decode(?W, "ok", bytes), do: {:ok, %{"bytes" => byte_size(bytes)}}
  defp decode(?D, "ok", _), do: {:ok, %{"created" => true}}
  defp decode(?C, "ok", mode), do: {:ok, %{"mode" => mode}}
  defp decode(_, _, _), do: {:error, :failed}
end
