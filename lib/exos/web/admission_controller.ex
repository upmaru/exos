defmodule ExOS.Web.AdmissionController do
  @moduledoc """
  `GET /admission` for the router's `forward_auth`.

  The router sends the original request's headers with `X-Forwarded-Method`,
  `X-Forwarded-Host` and `X-Forwarded-Uri`. On success the answer is `204` with the
  verified identity and the journal sequence in headers the router copies onto the
  forwarded request. For a streamed body it also has the gateway's public key, with which
  the provider verifies the end record. Refusals are typed JSON errors.
  """

  use Phoenix.Controller, formats: [:json]

  alias ExOS.Admission
  alias ExOS.Admission.{Admitted, Error}

  def show(conn, _params) do
    request = %Admission.Request{
      assertion: header(conn, "exos-assertion"),
      method: header(conn, "x-forwarded-method"),
      host: header(conn, "x-forwarded-host"),
      uri: header(conn, "x-forwarded-uri"),
      headers: conn.req_headers
    }

    case Admission.admit(request) do
      {:ok, admitted} -> admitted(conn, admitted)
      {:error, error} -> refused(conn, error)
    end
  end

  defp admitted(conn, %Admitted{assertion: assertion, journal_sequence: sequence} = admitted) do
    key = admitted.gateway_key

    conn
    |> put_resp_header("exos-principal", assertion.principal)
    |> put_resp_header("exos-gateway", assertion.gateway)
    |> put_resp_header("exos-scopes", Enum.join(assertion.scopes, " "))
    |> put_resp_header("exos-target", assertion.target)
    |> put_resp_header("exos-assertion-id", assertion.id)
    |> put_resp_header("exos-journal-sequence", Integer.to_string(sequence))
    |> put_present("exos-client-sha256", assertion.tls_client_sha256)
    |> put_present("exos-gateway-key", key && Base.url_encode64(key, padding: false))
    |> send_resp(204, "")
  end

  @doc false
  def refused(conn, %Error{} = error) do
    conn
    |> then(fn conn ->
      if Error.status(error) == 401,
        do: put_resp_header(conn, "www-authenticate", "exos-assertion"),
        else: conn
    end)
    |> put_status(Error.status(error))
    |> json(Error.to_map(error))
  end

  # A repeated header is ambiguous, so only a single value is accepted.
  defp header(conn, name) do
    case get_req_header(conn, name) do
      [value] -> value
      _ -> nil
    end
  end

  defp put_present(conn, _name, nil), do: conn
  defp put_present(conn, name, value), do: put_resp_header(conn, name, value)
end
