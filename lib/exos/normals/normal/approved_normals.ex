defmodule ExOS.Normals.Normal.ApprovedNormals do
  @moduledoc "How a revision of a normal changes state. One that ended never comes back."
  use Eventful.Transition, repo: ExOS.Repo
  @behaviour Eventful.Handler

  alias ExOS.Normals.Normal

  Normal
  |> transition([from: "active", to: "replaced", via: "replace"], fn changes ->
    transit(changes)
  end)

  Normal
  |> transition([from: "active", to: "withdrawn", via: "withdraw"], fn changes ->
    transit(changes)
  end)
end
