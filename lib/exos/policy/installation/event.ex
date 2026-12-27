defmodule ExOS.Policy.Installation.Event do
  @moduledoc false
  # Eventful needs this schema to build a transition. It is never stored.
  use Eventful,
    parent: {:resource, ExOS.Policy.Installation},
    actor: {:actor, ExOS.Lifecycle.Actor}

  handle(:policy_installations, using: ExOS.Policy.Installation.PolicyInstallations)
end
