defmodule ExOS.Provider.Routed do
  @moduledoc """
  A request that the router sends to the provider's own handler, after ExOS admitted it.

  The SDK reports how each of them ended (`ExOS.Provider.Recorder`). Only the handler knows
  what the request made, so it says so with `created/2`.
  """
  alias ExOS.Provider.Outcomes

  # A path with an escape or a dot may lead somewhere else, so it does not count.
  @protocol_path ~r"\A/provider/[^.%]*\z"
  @safe_methods ~w(GET HEAD OPTIONS)

  @doc """
  Names the resource that this request made, for its outcome. Takes the `:cowboy_req` or the
  `Plug.Conn` of the request, and has to come before the answer.

  ExOS takes 1 to 256 letters, digits and `. _ : -`. Another ID is logged and left out. The
  backend has already accepted the request, so this never raises for one.
  """
  @spec created(map(), String.t()) :: :ok
  def created(%{adapter: {_, req}}, id), do: created(req, id)
  def created(%{pid: _, streamid: _} = req, id), do: :cowboy_req.cast({:exos_created, id}, req)

  @doc false
  def request?(req), do: not (req.path =~ @protocol_path)

  @doc false
  def changes?(req), do: req.method not in @safe_methods

  # The admission, which the router names. Without one ExOS could not match an outcome.
  @doc false
  def sequence(req) do
    with text when is_binary(text) <- req.headers["exos-journal-sequence"],
         true <- text =~ ~r/\A[1-9][0-9]{0,15}\z/,
         sequence = String.to_integer(text),
         true <- sequence <= Outcomes.max_sequence() do
      sequence
    else
      _ -> nil
    end
  end
end
