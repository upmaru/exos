defmodule ExOS.Provider.NotFound do
  @moduledoc false
  def init(req, state), do: {:ok, :cowboy_req.reply(404, req), state}
end
