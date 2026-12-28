defmodule ExOS.Capability.Approval.Event do
  @moduledoc false
  # Eventful needs this schema to build a transition. It is never stored.
  use Eventful,
    parent: {:resource, ExOS.Capability.Approval},
    actor: {:actor, ExOS.Lifecycle.Actor}

  handle(:capability_approvals, using: ExOS.Capability.Approval.CapabilityApprovals)
end
