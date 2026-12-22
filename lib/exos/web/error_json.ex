defmodule ExOS.Web.ErrorJSON do
  @moduledoc "Error bodies for requests no controller handled. They carry no host data."

  def render(template, _assigns) do
    %{
      "error" => %{
        "code" => error_code(template),
        "message" => Phoenix.Controller.status_message_from_template(template),
        "retryable" => false
      }
    }
  end

  defp error_code("404.json"), do: "unknown_route"
  defp error_code(template), do: "http_" <> String.replace_suffix(template, ".json", "")
end
