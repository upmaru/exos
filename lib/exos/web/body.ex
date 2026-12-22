defmodule ExOS.Web.Body do
  @moduledoc """
  Decodes the exact bytes `ExOS.Web.Receiver` verified. A body that is not
  unambiguous JSON is journaled as a refusal before the error response.
  """
  @behaviour Plug

  alias ExOS.{Admission, Assertion}
  alias ExOS.Web.{Receiver, RequestJSON}

  @impl true
  def init(_) do
    Plug.Parsers.init(
      parsers: [:json],
      body_reader: {Receiver, :read_body, []},
      pass: ["application/json"],
      json_decoder: RequestJSON,
      length: Assertion.max_inline_body()
    )
  end

  @impl true
  def call(conn, opts) do
    Plug.Parsers.call(conn, opts)
  rescue
    error in [Plug.Parsers.ParseError, Plug.Parsers.UnsupportedMediaTypeError] ->
      Admission.refused(conn.assigns.admitted, :invalid_body)
      reraise error, __STACKTRACE__
  end
end
