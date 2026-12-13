defmodule ExOS.Web.CatalogController do
  @moduledoc "Version negotiation and permission-filtered discovery for admitted gateways."
  use Phoenix.Controller, formats: [:json], log: false

  alias ExOS.Admission.Error
  alias ExOS.Catalog
  alias ExOS.Web.AdmissionController

  def index(conn, _params), do: serve(conn, :list)
  def search(conn, _params), do: serve(conn, :search)

  defp serve(%{assigns: %{admitted: %{assertion: assertion}}} = conn, action) do
    caller = Map.take(assertion, [:gateway, :principal, :target, :scopes])

    cond do
      not is_nil(assertion.generation) or not supported?(action, assertion.api_version) ->
        failure(conn, 400, :unsupported_execution_api)

      assertion.deadline <= System.os_time(:millisecond) ->
        AdmissionController.refused(conn, Error.new(:assertion_expired))

      action == :list ->
        reply(conn, Catalog.list(caller))

      true ->
        reply(conn, Catalog.search(caller, conn.body_params))
    end
  end

  defp supported?(:list, nil), do: true
  defp supported?(_, version), do: version == "1"

  defp reply(conn, {:ok, response}) do
    if conn.assigns.admitted.assertion.deadline <= System.os_time(:millisecond) do
      AdmissionController.refused(conn, Error.new(:assertion_expired))
    else
      conn |> put_resp_header("cache-control", "no-store") |> json(response)
    end
  end

  defp reply(conn, {:error, :invalid_search}), do: failure(conn, 400, :invalid_search)
  defp reply(conn, {:error, :limit_exceeded}), do: failure(conn, 413, :limit_exceeded)
  defp reply(conn, {:error, :catalog_unavailable}), do: failure(conn, 503, :catalog_unavailable)

  defp failure(conn, status, code) do
    conn |> put_status(status) |> json(%{error: %{code: code, retryable: status == 503}})
  end
end
