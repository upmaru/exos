defmodule ExOS.Workspace.Resolver do
  @moduledoc """
  Linux object resolution for a single, already authorized workspace ID.

  Operators map IDs to dedicated absolute directories in the application
  environment under this module. Keep the root and its ancestors under
  operator control, separate from credentials, policy and ExOS state.

  Results describe the objects the helper inspected. They are **not** permission
  to reopen a path. File operations must resolve and use the descriptors inside
  the same helper invocation. For a missing leaf the identity is its parent's.
  """

  @type object :: %{kind: :regular | :directory | :missing, device: integer(), inode: integer()}
  @type reason :: :denied | :invalid_path | :not_found | :unavailable

  @doc "Inspect one or both endpoints. Only the destination's final leaf may be missing."
  @spec resolve(String.t(), Path.t() | nil, Path.t() | nil) ::
          {:ok, %{source: object() | nil, destination: object() | nil}} | {:error, reason()}
  def resolve(workspace, source, destination \\ nil)

  def resolve(_, nil, nil), do: {:error, :invalid_path}

  def resolve(workspace, source, destination) do
    with {:ok, root} <- root(workspace),
         :ok <- validate(source),
         :ok <- validate(destination),
         {:ok, <<from::binary-size(17), to::binary-size(17)>>} <-
           request(:os.type(), [?I, root, 0, source || "", 0, destination || "", 0]) do
      {:ok, %{source: object(from), destination: object(to)}}
    else
      {:ok, _} -> {:error, :unavailable}
      {:error, :failed} -> {:error, :unavailable}
      error -> error
    end
  end

  @doc false
  def operate(workspace, path, op, destination)
      when op in [?P, ?M] and is_binary(path) and is_binary(destination) do
    with {:ok, root} <- root(workspace),
         :ok <- validate(path),
         :ok <- validate(destination) do
      request(:os.type(), [op, root, 0, path, 0, destination, 0])
    end
  end

  def operate(workspace, path, op, payload)
      when op in ~c"LRWDSCFXB" and is_binary(path) and byte_size(payload) <= 3072 do
    with {:ok, root} <- root(workspace),
         :ok <- validate_operation_path(op, path) do
      request(:os.type(), [op, root, 0, path, 0, payload])
    end
  end

  def operate(_, _, _, _), do: {:error, :invalid_path}

  @doc false
  def run_program(workspace, directory, payload, on_ready)
      when is_binary(directory) and byte_size(payload) <= 4096 do
    with {:ok, root} <- root(workspace),
         :ok <- validate_operation_path(?E, directory) do
      supervised([?E, root, 0, directory, 0, payload], on_ready)
    end
  end

  def run_program(_, _, _, _), do: {:error, :invalid_path}

  @doc false
  def clone_bundle(stage, executable)
      when byte_size(stage) < 4096 and byte_size(executable) < 4096 do
    supervised([?G, stage, 0, executable, 0], &receive_result(&1, nil))
  end

  defp supervised(request, on_ready) do
    with_port(:os.type(), fn port ->
      Port.command(port, request)

      receive do
        {^port, {:data, <<0, "ready">>}} -> on_ready.(port)
        {^port, {:data, <<0, result::binary>>}} -> receive_result(port, result)
        {^port, {:exit_status, code}} -> exit_error(code)
      after
        4_000 -> {:error, :failed}
      end
    end)
  end

  @doc false
  def publish_clone(workspace, path, %{kind: :missing, device: dev, inode: ino}, stage)
      when byte_size(stage) < 4096 do
    with {:ok, root} <- root(workspace),
         :ok <- validate(path) do
      request(:os.type(), [?N, root, 0, path, 0, <<dev::64, ino::64>>, stage, 0])
    end
  end

  defp validate_operation_path(op, ".") when op in [?L, ?S, ?E], do: :ok
  defp validate_operation_path(_, path), do: validate(path)

  defp root(workspace) do
    with true <- is_binary(workspace),
         %{^workspace => "/" <> relative = root} <- Application.get_env(:exos, __MODULE__, %{}),
         true <- byte_size(root) < 4096,
         :ok <- validate(relative) do
      {:ok, root}
    else
      _ -> {:error, :denied}
    end
  end

  defp validate(nil), do: :ok

  defp validate(path) when is_binary(path) and byte_size(path) in 1..4095 do
    parts = :binary.split(path, "/", [:global])

    if :binary.match(path, <<0>>) == :nomatch and
         Enum.all?(parts, &(byte_size(&1) in 1..255 and &1 not in [".", ".."])) do
      :ok
    else
      {:error, :invalid_path}
    end
  end

  defp validate(_), do: {:error, :invalid_path}

  @doc "Free bytes on the filesystem of a directory that the host configured. Linux only."
  @spec free(Path.t()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def free(directory) do
    with {:ok, <<bytes::64>>} <- request(:os.type(), [?V, directory, 0, 0]), do: {:ok, bytes}
  end

  @doc false
  def upload(workspace, path, size, send_chunks) when is_binary(path) and size in 0..8_388_608 do
    with {:ok, root} <- root(workspace),
         :ok <- validate(path) do
      header = [?U, root, 0, path, 0, <<size::32>>]
      with_port(:os.type(), &upload_packets(&1, header, send_chunks))
    end
  end

  defp upload_packets(port, header, send_chunks) do
    with :ok <- stage(port, header),
         :ok <- send_chunks.(fn chunk -> stage(port, [?+, chunk]) end) do
      Port.command(port, "!")
      receive_result(port, nil)
    end
  end

  # Acknowledgement is per packet. No commit packet is sent on an early
  # halt, timeout or exception, so closing the Port discards the staging fd.
  defp stage(port, packet) do
    Port.command(port, packet)

    receive do
      {^port, {:data, <<0, "ready">>}} -> :ok
      {^port, {:exit_status, code}} -> exit_error(code)
    after
      4_000 -> {:error, :incomplete}
    end
  end

  defp request(os, request) do
    with_port(os, fn port ->
      Port.command(port, request)
      receive_result(port, nil)
    end)
  end

  defp with_port({:unix, :linux}, fun) do
    executable = Application.app_dir(:exos, "priv/workspace")
    port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, {:packet, 2}])

    try do
      fun.(port)
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    _ in [ErlangError, ArgumentError] -> {:error, :failed}
  end

  defp with_port(_, _), do: {:error, :unavailable}

  defp receive_result(port, result) do
    receive do
      {^port, {:data, <<0, data::binary>>}} when is_nil(result) ->
        receive_result(port, data)

      {^port, {:exit_status, 0}} when is_binary(result) ->
        {:ok, result}

      {^port, {:exit_status, code}} ->
        exit_error(code)
    after
      4_000 -> {:error, :failed}
    end
  end

  defp exit_error(2), do: {:error, :not_found}
  defp exit_error(3), do: {:error, :denied}
  defp exit_error(4), do: {:error, :unavailable}
  defp exit_error(5), do: {:error, :limit_exceeded}
  defp exit_error(7), do: {:error, :incomplete}
  defp exit_error(_), do: {:error, :failed}

  defp object(<<0, 0::128>>), do: nil

  defp object(<<kind, device::64, inode::64>>) do
    %{
      kind: Map.fetch!(%{1 => :regular, 2 => :directory, 3 => :missing}, kind),
      device: device,
      inode: inode
    }
  end
end
