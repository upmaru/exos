defmodule ExOS.Web.JournalController do
  @moduledoc "Private, signed journal requests. Return only canonical entry fields and hashes."
  use Phoenix.Controller, formats: [:json], log: false
  alias ExOS.Admission
  alias ExOS.Admission.Error
  alias ExOS.Journal.Reader
  alias ExOS.Web.AdmissionController

  def index(conn, _), do: serve(conn, :index)
  def checkpoint(conn, _), do: serve(conn, :checkpoint)

  defp serve(%{assigns: %{admitted: %{assertion: a}}} = conn, action) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    cond do
      a.api_version != "1" or not is_nil(a.generation) ->
        fail(conn, 400, :unsupported_execution_api)

      expired?(a) ->
        expired(conn)

      true ->
        reply(conn, a, read(a, action, conn.query_string))
    end
  end

  defp read(a, :checkpoint, ""), do: Reader.checkpoint(a)
  defp read(a, :index, ""), do: Reader.page(a, 0)

  defp read(a, :index, "after=" <> value) when byte_size(value) in 1..16 do
    with {n, ""} when n in 0..9_007_199_254_740_991 <- Integer.parse(value),
         ^value <- Integer.to_string(n) do
      Reader.page(a, n)
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp read(_, _, _), do: {:error, :invalid_cursor}

  defp reply(conn, a, {:ok, response}) do
    if expired?(a), do: expired(conn), else: json(conn, response)
  end

  defp reply(conn, _, {:error, :forbidden}), do: fail(conn, 403, :journal_forbidden)
  defp reply(conn, _, {:error, :invalid_cursor}), do: fail(conn, 400, :invalid_cursor)
  defp reply(conn, _, _), do: AdmissionController.refused(conn, Error.new(:journal_unavailable))
  defp expired?(a), do: a.deadline <= System.system_time(:millisecond)

  defp expired(conn) do
    Admission.refused(conn.assigns.admitted, :assertion_expired)
    AdmissionController.refused(conn, Error.new(:assertion_expired))
  end

  defp fail(conn, status, code) do
    Admission.refused(conn.assigns.admitted, code)
    conn |> put_status(status) |> json(%{error: %{code: code, retryable: false}})
  end
end
