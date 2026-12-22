defmodule ExOS.SchemaTest do
  use ExOS.DataCase

  alias ExOS.UUIDv7

  defmodule Parent do
    use ExOS.Schema

    schema "schema_test_parents" do
      field :name, :string
    end
  end

  defmodule Child do
    use ExOS.Schema

    schema "schema_test_children" do
      belongs_to :parent, Parent
    end
  end

  setup do
    Repo.query!("CREATE TABLE schema_test_parents (id TEXT PRIMARY KEY, name TEXT) STRICT")

    Repo.query!("""
    CREATE TABLE schema_test_children (
      id TEXT PRIMARY KEY,
      parent_id TEXT REFERENCES schema_test_parents (id)
    ) STRICT
    """)

    :ok
  end

  test "schemas get a UUIDv7 primary key and UUIDv7 foreign keys" do
    assert Parent.__schema__(:primary_key) == [:id]
    assert Parent.__schema__(:type, :id) == UUIDv7
    assert Child.__schema__(:type, :parent_id) == UUIDv7
  end

  test "the primary key is generated before insert and stored as text" do
    parent = Repo.insert!(%Parent{name: "web"})
    child = Repo.insert!(%Child{parent_id: parent.id})

    assert {:ok, _} = UUIDv7.timestamp(parent.id)
    assert {:ok, _} = UUIDv7.timestamp(child.id)
    assert Repo.get!(Parent, parent.id).name == "web"
    assert Repo.get!(Child, child.id).parent_id == parent.id

    assert Repo.query!("SELECT id, typeof(id) FROM schema_test_parents").rows == [
             [parent.id, "text"]
           ]
  end

  test "a malformed ID is refused before it reaches the database" do
    assert_raise Ecto.Query.CastError, fn -> Repo.get(Parent, Ecto.UUID.generate()) end
  end
end
