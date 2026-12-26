defmodule ExOS.Policy.Authority do
  @moduledoc """
  What a central authority signs with ML-DSA-65.

    * A policy: `"exos-policy/1" <> <<0>> <>` the exact document bytes.
    * A confirmation that a revision is the current one:
      `"exos-policy-confirmation/1" <> <<0>> <>` canonical JSON of the issuer, target,
      generation, installation, revision, digest, nonce and issue time.

  The nonce comes from the host and is used once, so a recorded confirmation proves
  nothing later. The installation ID changes when a host loses its policy storage.
  An authority must confirm a generation only for the installation it enrolled.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.Policy.Settings
  alias Teals.MLDSA65

  @policy "exos-policy/1" <> <<0>>
  @confirmation "exos-policy-confirmation/1" <> <<0>>
  @fields ~w(issuer target generation installation revision digest nonce issued_at)

  @type signature :: %{key_id: String.t(), signature: binary()}

  @spec policy_message(binary()) :: binary()
  def policy_message(document), do: @policy <> document

  @spec confirmation_message(binary()) :: binary()
  def confirmation_message(payload), do: @confirmation <> payload

  @spec verify_policy(Settings.t(), binary(), signature() | nil) ::
          :ok | {:error, :policy_untrusted}
  def verify_policy(settings, document, signature),
    do: verify(settings, policy_message(document), signature)

  @doc "Returns the statement of an authentic confirmation. Its contents are not checked yet."
  @spec verify_confirmation(Settings.t(), binary(), signature()) ::
          {:ok, map()} | {:error, :policy_untrusted | :confirmation_malformed}
  def verify_confirmation(settings, payload, signature) do
    with :ok <- verify(settings, confirmation_message(payload), signature),
         {:ok, %{"issued_at" => issued_at, "revision" => revision} = statement}
         when is_integer(issued_at) and is_integer(revision) <-
           CanonicalJSON.decode_canonical(payload),
         true <- Enum.sort(Map.keys(statement)) == Enum.sort(@fields) do
      {:ok, statement}
    else
      {:error, :policy_untrusted} = error -> error
      _ -> {:error, :confirmation_malformed}
    end
  end

  defp verify(%Settings{keys: keys}, message, %{key_id: key_id, signature: signature})
       when is_map_key(keys, key_id) and is_binary(signature) do
    case MLDSA65.verify(keys[key_id], message, signature) do
      :ok -> :ok
      _ -> {:error, :policy_untrusted}
    end
  end

  defp verify(_, _, _), do: {:error, :policy_untrusted}
end
