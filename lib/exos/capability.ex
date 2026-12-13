defmodule ExOS.Capability do
  @moduledoc """
  Contract for trusted, host-installed read-only capabilities.
  The implementing module is the private binding. Every descriptor field is public.
  """

  alias ExOS.Capability.Schema

  @type context :: %{
          gateway: String.t(),
          principal: String.t(),
          target: String.t(),
          correlation_id: ExOS.UUIDv7.t()
        }
  @type failure :: :not_found | :unavailable | :limit_exceeded | :failed
  @type descriptor :: %{
          operation_id: String.t(),
          contract_version: String.t(),
          description: String.t(),
          input_schema: map(),
          result_schema: map(),
          permissions: [String.t()],
          effects: :read_only,
          idempotent: true,
          failure_codes: [failure()],
          approval: :none,
          rollback: :not_applicable
        }
  @callback descriptor() :: descriptor()
  @callback execute(context(), map()) :: {:ok, map()} | {:error, failure()}

  @doc false
  def valid?(
        %{
          operation_id: id,
          contract_version: version,
          description: description,
          input_schema: input,
          result_schema: result,
          permissions: permissions,
          effects: :read_only,
          idempotent: true,
          failure_codes: codes,
          approval: :none,
          rollback: :not_applicable
        } = descriptor
      )
      when map_size(descriptor) == 11 do
    metadata?(id, version, description) and
      Schema.valid?(input) and Schema.valid?(result) and
      unique_list?(permissions, &permission?/1) and
      unique_list?(codes, &(&1 in [:not_found, :unavailable, :limit_exceeded, :failed]))
  end

  def valid?(_), do: false

  defp metadata?(id, version, description)
       when byte_size(id) <= 128 and byte_size(version) <= 128 and
              byte_size(description) in 1..1024 do
    Regex.match?(~r/\A[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)+\z/, id) and
      Regex.match?(~r/\A[A-Za-z0-9._:-]+\z/, version) and
      String.valid?(description) and String.trim(description) != ""
  end

  defp metadata?(_, _, _), do: false

  defp unique_list?(values, check) when length(values) in 1..64,
    do: Enum.uniq(values) == values and Enum.all?(values, check)

  defp unique_list?(_, _), do: false

  defp permission?(value) do
    is_binary(value) and byte_size(value) <= 128 and
      Regex.match?(~r/\A[a-z0-9_-]+(\.[a-z0-9_-]+)*\z/, value)
  end
end
