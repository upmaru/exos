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
      when op in ~c"LRWDSCFX" and is_binary(path) and byte_size(payload) <= 3072 do
    with {:ok, root} <- root(workspace),
         :ok <- validate_operation_path(op, path) do
      request(:os.type(), [op, root, 0, path, 0, payload])
    end
  end

  def operate(_, _, _, _), do: {:error, :invalid_path}

  defp validate_operation_path(op, ".") when op in [?L, ?S], do: :ok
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

  defp request({:unix, :linux}, request) do
    executable = Application.app_dir(:exos, "priv/workspace")
    port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, {:packet, 2}])

    try do
      Port.command(port, request)
      receive_result(port, nil)
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    _ in [ErlangError, ArgumentError] -> {:error, :failed}
  end

  defp request(_, _), do: {:error, :unavailable}

  defp receive_result(port, result) do
    receive do
      {^port, {:data, <<0, data::binary>>}} when is_nil(result) ->
        receive_result(port, data)

      {^port, {:exit_status, 0}} when is_binary(result) ->
        {:ok, result}

      {^port, {:exit_status, 2}} ->
        {:error, :not_found}

      {^port, {:exit_status, 3}} ->
        {:error, :denied}

      {^port, {:exit_status, 4}} ->
        {:error, :unavailable}

      {^port, {:exit_status, 5}} ->
        {:error, :limit_exceeded}

      {^port, {:exit_status, _}} ->
        {:error, :failed}
    after
      4_000 -> {:error, :failed}
    end
  end

  defp object(<<0, 0::128>>), do: nil

  defp object(<<kind, device::64, inode::64>>) do
    %{
      kind: Map.fetch!(%{1 => :regular, 2 => :directory, 3 => :missing}, kind),
      device: device,
      inode: inode
    }
  end
end
