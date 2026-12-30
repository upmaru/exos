defmodule ExOS.Policy.Settings do
  @moduledoc """
  The trusted deployment configuration that selects a policy mode.

      config :exos, ExOS.Policy.Store,
        mode: :enrolled,
        issuer: "opsmaru",
        target: "tgt_7c1f9e",
        generation: 3,
        keys: %{"k1" => <<raw ML-DSA-65 public key>>},
        continuity: {MyContinuity, []}

  `target` names the host that the policy is for. In `:baseline` and `:standalone` mode it
  can be left out. `ExOS.Policy.Store` then takes the host ID of the seed. An enrollment
  names its target itself.

  `generation` and `keys` are required in `:enrolled` mode and refused in the others.
  `continuity` is optional and only for `:enrolled`. See `ExOS.Policy.Continuity`.
  """

  @principal ~r/\A[A-Za-z0-9._:@\/+-]{1,256}\z/
  @identifier ~r/\A[A-Za-z0-9._:-]{1,128}\z/

  defstruct [:mode, :issuer, :target, :continuity, generation: 0, keys: %{}]

  @type t :: %__MODULE__{
          mode: ExOS.Policy.mode(),
          issuer: String.t(),
          target: String.t() | nil,
          generation: non_neg_integer(),
          keys: %{String.t() => <<_::15_616>>},
          continuity: {module(), term()} | nil
        }

  @spec parse(keyword()) :: {:ok, t()} | {:error, :policy_settings_invalid}
  def parse(options) do
    settings = struct!(__MODULE__, options)

    if matches?(settings.issuer, @principal) and target?(settings) and
         mode?(settings),
       do: {:ok, settings},
       else: {:error, :policy_settings_invalid}
  rescue
    _ -> {:error, :policy_settings_invalid}
  end

  defp target?(%{mode: mode, target: nil}), do: mode != :enrolled
  defp target?(%{target: target}), do: matches?(target, @identifier)

  defp mode?(%{mode: :enrolled, generation: generation, keys: keys} = settings) do
    is_integer(generation) and generation > 0 and is_map(keys) and map_size(keys) > 0 and
      Enum.all?(keys, fn {id, key} ->
        matches?(id, @identifier) and is_binary(key) and byte_size(key) == 1952
      end) and continuity?(settings.continuity)
  end

  defp mode?(%{mode: mode, generation: 0, keys: keys, continuity: nil}),
    do: mode in [:baseline, :standalone] and keys == %{}

  defp mode?(_), do: false

  defp continuity?(nil), do: true

  defp continuity?({module, _}) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :read, 1) and
      function_exported?(module, :write, 2)
  end

  defp continuity?(_), do: false

  defp matches?(value, regex), do: is_binary(value) and Regex.match?(regex, value)
end
