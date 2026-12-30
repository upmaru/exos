defmodule ExOS.Normals.Normal.Event do
  @moduledoc false
  # Eventful needs this schema to build a transition. It is never stored.
  use Eventful,
    parent: {:resource, ExOS.Normals.Normal},
    actor: {:actor, ExOS.Lifecycle.Actor}

  handle(:approved_normals, using: ExOS.Normals.Normal.ApprovedNormals)
end
