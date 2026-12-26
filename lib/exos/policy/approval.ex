defmodule ExOS.Policy.Approval do
  @moduledoc """
  A recorded approval of one exact plan, as policy evaluation sees it.

  The caller has already verified the approver's signed decision and that the
  approval is unspent. Consuming it once belongs to the admission transaction.
  `installation` ties it to the policy installation it was given under, so it does
  not survive a change of mode.
  """

  @fields [
    :approver,
    :principal,
    :target,
    :generation,
    :operation,
    :plan_digest,
    :installation,
    :expires_at
  ]
  @enforce_keys @fields
  defstruct @fields

  @type t :: %__MODULE__{
          approver: String.t(),
          principal: String.t(),
          target: String.t(),
          generation: pos_integer() | nil,
          operation: String.t(),
          plan_digest: String.t(),
          installation: String.t(),
          expires_at: pos_integer()
        }
end
