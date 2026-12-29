defmodule ExOS.IncusAccess.AccessListTest do
  use ExUnit.Case, async: true

  import ExOS.IncusAccess.Lists

  alias ExOS.CanonicalJSON
  alias ExOS.IncusAccess.AccessList

  setup do
    {private, authority} = authority()
    {:ok, private: private, authority: authority}
  end

  defp accept(text, authority, seen \\ nil, now \\ now()),
    do: AccessList.accept(text, authority, start(), seen, now)

  # The highest list so far has revision 12, generation 2 and two projects.
  defp seen(context) do
    changes = %{"generation" => 2, "projects" => ["agents", "builds"], "revoked" => [print("a")]}
    {:ok, list} = accept(signed(context.private, changes), context.authority)
    {changes, AccessList.seen(list)}
  end

  defp print(digit), do: String.duplicate(digit, 64)

  test "a genuine list is accepted", context do
    changes = %{"projects" => ["builds", "agents"], "revoked" => [print("b"), print("a")]}
    assert {:ok, list} = accept(signed(context.private, changes), context.authority)
    assert %{revision: 12, generation: 1, issuer: "macus", target: "exos-vz-1"} = list
    assert list.projects == ["agents", "builds"]
    assert list.revoked == [print("a"), print("b")]
    assert list.issued_at == now()
  end

  describe "refused for its signature:" do
    test "a changed list", context do
      [_, _, signature] = String.split(signed(context.private), ".")
      changed = CanonicalJSON.encode!(claims(%{"projects" => ["agents", "other"]}))
      text = "v1.#{Base.url_encode64(changed, padding: false)}.#{signature}"
      assert accept(text, context.authority) == {:error, :signature_invalid}
    end

    test "a list of another key", context do
      {other, _} = authority()
      assert accept(signed(other), context.authority) == {:error, :signature_invalid}
    end

    test "the content of a list, signed as an assertion or as a policy", context do
      payload = CanonicalJSON.encode!(claims())
      good = signed_bytes(context.private, "exos-incus-access/1", payload)
      assert {:ok, _} = accept(good, context.authority)

      for domain <- ["exos-assertion/1", "exos-policy/1", "exos-incus-access/2"] do
        text = signed_bytes(context.private, domain, payload)
        assert accept(text, context.authority) == {:error, :signature_invalid}
      end
    end
  end

  test "a genuine assertion or policy is not a list", context do
    assertion = %{"audience" => "exos-vz-1", "gateway" => "macus", "scopes" => ["policy.write"]}
    policy = claims(%{"format" => "exos-policy/1", "kind" => "central", "grants" => []})

    for {domain, document} <- [{"exos-assertion/1", assertion}, {"exos-policy/1", policy}] do
      text = signed_bytes(context.private, domain, CanonicalJSON.encode!(document))
      assert accept(text, context.authority) == {:error, :list_malformed}
    end
  end

  test "a list of another issuer, host or start is refused", context do
    for {field, reason} <- [issuer: :wrong_issuer, target: :wrong_target, start: :wrong_start] do
      text = signed(context.private, %{to_string(field) => print("0") |> binary_part(0, 32)})
      assert accept(text, context.authority) == {:error, reason}
    end
  end

  describe "malformed:" do
    test "a missing field", context do
      for field <- Map.keys(claims()) do
        text = AccessList.sign(Map.delete(claims(), field), context.private)
        assert accept(text, context.authority) == {:error, :list_malformed}, field
      end
    end

    test "an unknown field", context do
      text = signed(context.private, %{"expires_at" => now()})
      assert accept(text, context.authority) == {:error, :list_malformed}
    end

    test "a value that its field cannot have", context do
      names = for n <- 1..65, do: "p#{n}"
      prints = for n <- 1..65, do: String.pad_leading("#{n}", 64, "0")

      for {field, values} <- %{
            "format" => [nil, 1, "exos-policy/1"],
            "issuer" => ["", "a b", nil, String.duplicate("a", 129)],
            "target" => ["", "a/b", 1],
            "start" => ["", String.duplicate("A", 32), String.duplicate("0", 31), nil],
            "issued_at" => [-1, "1", nil],
            "revision" => [0, -1, "1", nil],
            "generation" => [0, -1, "1", nil],
            "projects" => [
              nil,
              "agents",
              [1],
              [""],
              ["*"],
              ["a/b"],
              ["a\n"],
              [String.duplicate("a", 256)],
              ["agents", "agents"],
              names
            ],
            "revoked" => [
              nil,
              ["agents"],
              [String.duplicate("A", 64)],
              [print("a"), print("a")],
              prints
            ]
          },
          value <- values do
        text = signed(context.private, %{field => value})

        assert accept(text, context.authority) == {:error, :list_malformed},
               "#{field}: #{inspect(value)}"
      end
    end

    test "another spelling of a genuine list", context do
      text = signed(context.private)
      ["v1", payload, signature] = String.split(text, ".")
      spaced = Jason.encode!(claims(), pretty: true)

      for other <- [
            "",
            "v1",
            "v2.#{payload}.#{signature}",
            "v1.#{payload}",
            "#{text}.",
            "#{text}\n",
            " #{text}",
            "v1.#{payload}=.#{signature}",
            "v1.#{payload}.#{binary_part(signature, 0, 4408)}",
            signed_bytes(context.private, "exos-incus-access/1", spaced),
            signed_bytes(context.private, "exos-incus-access/1", "[]"),
            signed_bytes(context.private, "exos-incus-access/1", "not JSON")
          ] do
        assert accept(other, context.authority) == {:error, :list_malformed}
      end
    end

    test "unused bits at the end of the payload", context do
      # Only a payload whose length is no multiple of three has them.
      [text | _] =
        for name <- ["a", "aa"],
            text = signed(context.private, %{"projects" => [name]}),
            [_, payload, _] = String.split(text, "."),
            rem(byte_size(payload), 4) != 0,
            do: text

      assert {:ok, _} = accept(text, context.authority)
      [_, payload, signature] = String.split(text, ".")
      {start, last} = String.split_at(payload, -1)
      other = "v1.#{start}#{next(last)}.#{signature}"

      assert Base.url_decode64(start <> next(last), padding: false) ==
               Base.url_decode64(payload, padding: false)

      assert accept(other, context.authority) == {:error, :list_malformed}
    end

    test "a list that is too long", context do
      longest = %{
        "issuer" => "macus",
        "projects" => for(n <- 10..73, do: "#{n}" <> String.duplicate("a", 253)),
        "revoked" => for(n <- 10..73, do: "#{n}" <> String.duplicate("a", 62))
      }

      assert {:ok, _} = accept(signed(context.private, longest), context.authority)

      # Refused for its length alone. It would be a later format otherwise.
      later = %{"format" => "exos-incus-access/2", "note" => String.duplicate("a", 50_000)}
      huge = signed(context.private, later)
      assert byte_size(huge) > 65_536
      assert accept(huge, context.authority) == {:error, :list_malformed}
    end

    test "a later format says so", context do
      text = signed(context.private, %{"format" => "exos-incus-access/2", "expires_at" => 1})
      assert accept(text, context.authority) == {:error, :format_unsupported}
    end
  end

  describe "after revision 12 of generation 2," do
    test "the same list is accepted again, also for a new start and in another order", context do
      {changes, seen} = seen(context)
      again = %{"projects" => ["builds", "agents"], "issued_at" => now() + 1}

      for more <- [%{}, again] do
        text = signed(context.private, Map.merge(changes, more))
        assert {:ok, list} = accept(text, context.authority, seen)
        assert AccessList.seen(list) == seen
      end

      restarted = String.duplicate("1", 32)
      text = signed(context.private, Map.put(changes, "start", restarted))
      assert {:ok, _} = AccessList.accept(text, context.authority, restarted, seen, now())
      assert accept(text, context.authority, seen) == {:error, :wrong_start}
    end

    test "the same revision with other content is refused", context do
      {changes, seen} = seen(context)

      for other <- [
            %{"generation" => 3},
            %{"projects" => ["agents"]},
            %{"projects" => ["agents", "builds", "other"]},
            %{"revoked" => []}
          ] do
        text = signed(context.private, Map.merge(changes, other))
        assert accept(text, context.authority, seen) == {:error, :revision_conflict}
      end
    end

    test "a lower number is refused, and a higher revision accepted", context do
      {changes, seen} = seen(context)
      list = &signed(context.private, Map.merge(changes, &1))

      assert accept(list.(%{"revision" => 11}), context.authority, seen) ==
               {:error, :old_revision}

      assert accept(list.(%{"revision" => 13, "generation" => 1}), context.authority, seen) ==
               {:error, :old_generation}

      assert {:ok, next} =
               accept(
                 list.(%{"revision" => 13, "generation" => 3, "projects" => []}),
                 context.authority,
                 seen
               )

      assert %{revision: 13, generation: 3} = AccessList.seen(next)
    end
  end

  describe "keys:" do
    test "each present key of the gateway may sign", context do
      {other, key} = key("k2")
      both = %{context.authority | keys: context.authority.keys ++ [key]}

      for private <- [context.private, other],
          do: assert({:ok, _} = accept(signed(private), both))
    end

    test "a key counts only in its time, whatever the list says" do
      {private, authority} = authority(not_before: now(), not_after: now() + 1000)
      list = signed(private)

      assert {:ok, _} = accept(list, authority, nil, now())
      assert {:ok, _} = accept(list, authority, nil, now() + 1000)

      for outside <- [now() - 1, now() + 1001],
          do: assert(accept(list, authority, nil, outside) == {:error, :signature_invalid})
    end
  end

  # The next character of the alphabet differs in the lowest bit.
  defp next(character) do
    alphabet = Enum.map(Enum.concat([?A..?Z, ?a..?z, ?0..?9, ~c"-_"]), &<<&1>>)
    index = Enum.find_index(alphabet, &(&1 == character))
    Enum.at(alphabet, Bitwise.bxor(index, 1))
  end
end
