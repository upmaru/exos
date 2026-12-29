defmodule ExOS.IncusAccess.AuthorityTest do
  use ExUnit.Case, async: true

  alias ExOS.IncusAccess.{AccessList, Authority, Lists}

  @moduletag :tmp_dir

  defp gateway(id, keys) do
    keys =
      for {_, key} <- keys do
        %{
          "key_id" => key.key_id,
          "public_key" => Base.url_encode64(key.public_key, padding: false)
        }
      end

    %{"id" => id, "keys" => keys}
  end

  defp write(path, gateways) do
    seed = %{
      "version" => 1,
      "host_id" => "exos-vz-1",
      "domain" => "macus.internal",
      "gateways" => gateways
    }

    File.write!(path, JSON.encode!(seed))
  end

  setup %{tmp_dir: tmp}, do: {:ok, seed: Path.join(tmp, "seed.json")}

  test "it has the keys of its own gateway and no other", %{seed: seed} do
    [first, second, other] = for id <- ~w(k1 k2 k3), do: Lists.key(id)
    write(seed, [gateway("macus", [first, second]), gateway("other", [other])])

    assert {:ok, %{gateway: "macus", host_id: "exos-vz-1"} = authority} =
             Authority.load(seed, "macus")

    assert Enum.sort(Authority.keys_at(authority, Lists.now())) ==
             Enum.sort(for {_, key} <- [first, second], do: key.public_key)
  end

  test "a changed seed counts at once", %{seed: seed} do
    [{old, _} = first, second] = for id <- ~w(k1 k2), do: Lists.key(id)
    write(seed, [gateway("macus", [first])])
    {:ok, before} = Authority.load(seed, "macus")
    assert {:ok, _} = accept(Lists.signed(old), before)

    write(seed, [gateway("macus", [second])])
    {:ok, later} = Authority.load(seed, "macus")
    assert accept(Lists.signed(old), later) == {:error, :signature_invalid}
  end

  test "without a usable seed or a key of the gateway there is no authority", %{seed: seed} do
    assert Authority.load(seed, "macus") == {:error, :no_authority}
    File.write!(seed, "{")
    assert Authority.load(seed, "macus") == {:error, :no_authority}
    write(seed, [gateway("other", [Lists.key("k1")])])
    assert Authority.load(seed, "macus") == {:error, :no_authority}
  end

  defp accept(text, authority),
    do: AccessList.accept(text, authority, Lists.start(), nil, Lists.now())
end
