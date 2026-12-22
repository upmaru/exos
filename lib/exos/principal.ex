defmodule ExOS.Principal do
  @moduledoc """
  A durable actor identity. The key is the exact signed principal, and the
  kind is descriptive only. Authority always comes from admission and policy.
  """
  use ExOS.Schema

  schema "principals" do
    field :key, :string
    field :kind, :string
    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def kind("owner"), do: "owner"
  def kind("macus-owner:" <> _), do: "owner"
  def kind("owner:" <> _), do: "owner"
  def kind("gateway:" <> _), do: "gateway"
  def kind(_), do: "agent"
end
