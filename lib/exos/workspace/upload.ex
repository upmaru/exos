defmodule ExOS.Workspace.Upload do
  @moduledoc """
  Publish one approved binary stream. The trusted adapter supplies a lazy
  enumerable of raw chunks to Dispatcher.dispatch_stream/6. Only the manifest
  is an operation input. The helper never receives a commit until the complete
  source matches the approved size and SHA-256 and policy is still current.
  """
  @behaviour ExOS.Capability

  alias ExOS.Workspace.Resolver

  @max_bytes 8_388_608
  @max_chunks 4096
  @chunk_bytes 3072

  @impl true
  def descriptor do
    fields = %{
      "bytes" => %{"type" => "integer"},
      "sha256" => %{"type" => "string", "maxLength" => 64}
    }

    descriptor =
      ExOS.Workspace.descriptor({
        :upload,
        "Publish a complete workspace file from a verified binary stream.",
        "Preview bytes (0 to #{@max_bytes}) and lowercase SHA-256 hex. The local adapter supplies at most #{@max_chunks} raw chunks of 1 to #{@chunk_bytes} bytes via dispatch_stream/6.",
        fields,
        Map.put(fields, "complete", %{"type" => "boolean"})
      })

    %{
      descriptor
      | failure_codes: [:not_found, :unavailable, :failed, :incomplete, :transfer_limit]
    }
  end

  @impl true
  def execute(_, _), do: {:error, :incomplete}

  @impl true
  def execute_stream(_, %{"bytes" => size} = input, chunks, current?)
      when size in 0..@max_bytes do
    with true <- byte_size(input["sha256"]) == 64,
         {:ok, expected} <- Base.decode16(input["sha256"], case: :lower),
         {:ok, "ok"} <-
           Resolver.upload(input["workspace"], input["path"], size, fn send_chunk ->
             transfer(chunks, send_chunk, size, expected, current?)
           end) do
      {:ok, %{"complete" => true, "bytes" => size, "sha256" => input["sha256"]}}
    else
      invalid when invalid in [false, :error] -> {:error, :incomplete}
      {:ok, _} -> {:error, :failed}
      {:error, reason} when reason in [:invalid_path, :denied] -> {:error, :unavailable}
      error -> error
    end
  end

  def execute_stream(_, _, _, _), do: {:error, :transfer_limit}

  defp transfer(chunks, send_chunk, size, expected, current?) do
    initial = {size, @max_chunks, :crypto.hash_init(:sha256)}

    case Enum.reduce_while(chunks, initial, &push(&1, &2, send_chunk)) do
      {0, _, hash} ->
        if :crypto.hash_final(hash) == expected and current?.(),
          do: :ok,
          else: {:error, :incomplete}

      {:error, _} = error ->
        error

      _ ->
        {:error, :incomplete}
    end
  catch
    # Adapter disconnects must not leak source diagnostics or publish a prefix.
    _, _ -> {:error, :incomplete}
  end

  defp push(chunk, {left, remaining, hash}, send_chunk)
       when remaining > 0 and is_binary(chunk) and byte_size(chunk) in 1..@chunk_bytes do
    with true <- byte_size(chunk) <= left,
         :ok <- send_chunk.(chunk) do
      {:cont, {left - byte_size(chunk), remaining - 1, :crypto.hash_update(hash, chunk)}}
    else
      false -> {:halt, {:error, :incomplete}}
      {:error, _} = error -> {:halt, error}
    end
  end

  defp push(_, _, _), do: {:halt, {:error, :transfer_limit}}
end
