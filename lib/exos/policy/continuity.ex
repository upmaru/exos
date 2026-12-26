defmodule ExOS.Policy.Continuity do
  @moduledoc """
  Evidence, kept outside the restorable disk, of the newest central policy a host held.

  A disk snapshot rolls back the policy database, its clock mark and everything else
  on that disk together. An enrolled host may use its policy after an offline restart
  only if a record that a snapshot cannot roll back names the same installation,
  generation, revision and digest. A deployment that has such a facility, for example
  a TPM counter or a store the hypervisor keeps, implements this behaviour. Without
  one the host has to confirm its policy online after every restart.

  `write/2` must be durable when it returns, and an implementation must never answer
  `read/1` with an older record than the last one written.
  """

  alias ExOS.Policy.Settings

  @type evidence :: %{
          issuer: String.t(),
          target: String.t(),
          generation: pos_integer(),
          installation: String.t(),
          revision: pos_integer(),
          digest: String.t()
        }

  @callback read(term()) :: {:ok, evidence()} | :none | {:error, term()}
  @callback write(evidence(), term()) :: :ok | {:error, term()}

  @doc """
  What the evidence says about this installation: the revision and digest it holds,
  nothing, or that the installation is not the one that was enrolled.
  """
  @spec check(Settings.t(), String.t()) ::
          {:ok, {pos_integer(), String.t()}}
          | :none
          | {:error, :enrollment_lost | :continuity_unavailable}
  def check(%Settings{continuity: nil}, _), do: :none

  def check(%Settings{continuity: {module, argument}} = settings, installation) do
    %{issuer: issuer, target: target, generation: generation} = settings

    case module.read(argument) do
      :none ->
        :none

      {:ok, %{issuer: ^issuer, target: ^target, generation: held} = evidence} ->
        cond do
          held < generation -> :none
          held > generation -> {:error, :enrollment_lost}
          evidence.installation != installation -> {:error, :enrollment_lost}
          true -> {:ok, {evidence.revision, evidence.digest}}
        end

      # Left by an enrollment with another authority or target.
      {:ok, %{issuer: _, target: _, generation: _}} ->
        :none

      _ ->
        {:error, :continuity_unavailable}
    end
  rescue
    _ -> {:error, :continuity_unavailable}
  catch
    _, _ -> {:error, :continuity_unavailable}
  end

  @spec write(Settings.t(), String.t(), pos_integer(), String.t()) ::
          :ok | {:error, :continuity_unavailable}
  def write(%Settings{continuity: nil}, _, _, _), do: :ok

  def write(%Settings{continuity: {module, argument}} = settings, installation, revision, digest) do
    evidence =
      settings
      |> Map.take([:issuer, :target, :generation])
      |> Map.merge(%{installation: installation, revision: revision, digest: digest})

    case module.write(evidence, argument) do
      :ok -> :ok
      _ -> {:error, :continuity_unavailable}
    end
  rescue
    _ -> {:error, :continuity_unavailable}
  catch
    _, _ -> {:error, :continuity_unavailable}
  end
end
