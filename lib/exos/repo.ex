defmodule ExOS.Repo do
  @moduledoc "ExOS's durable state: an Ecto repository on SQLite in the protected state directory."
  use Ecto.Repo, otp_app: :exos, adapter: Ecto.Adapters.SQLite3
end
