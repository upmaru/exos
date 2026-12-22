defmodule ExOS.CanonicalJSONTest do
  use ExUnit.Case, async: true

  alias ExOS.CanonicalJSON

  test "sorts keys, omits whitespace and writes integers plainly" do
    assert CanonicalJSON.encode!(%{"b" => [1, true, nil], "a" => %{"z" => "x", "y" => -3}}) ==
             ~s({"a":{"y":-3,"z":"x"},"b":[1,true,null]})
  end

  test "escapes only quotes, backslashes and control characters" do
    assert CanonicalJSON.encode!("a\"b\\c/é\n\u0001") == ~s("a\\"b\\\\c/é\\n\\u0001")
  end

  test "sorts keys by UTF-16 code units" do
    # U+FB33 sorts first in UTF-8 bytes, but U+1D11E (surrogates D834 DD1E) sorts first in UTF-16.
    assert CanonicalJSON.encode!(%{"\u{FB33}" => 2, "\u{1D11E}" => 1}) ==
             ~s({"\u{1D11E}":1,"\u{FB33}":2})
  end

  test "refuses floats, out-of-range integers and invalid UTF-8" do
    assert CanonicalJSON.encode(1.5) == {:error, :not_canonical}
    assert CanonicalJSON.encode(9_007_199_254_740_992) == {:error, :not_canonical}
    assert CanonicalJSON.encode(<<0xFF>>) == {:error, :not_canonical}
    assert CanonicalJSON.encode(%{:a => 1, "a" => 2}) == {:error, :not_canonical}
  end

  test "accepts only the canonical spelling when decoding" do
    assert CanonicalJSON.decode_canonical(~s({"a":1,"b":"x"})) == {:ok, %{"a" => 1, "b" => "x"}}

    for spelling <- [
          ~s({"b":"x","a":1}),
          ~s({"a": 1,"b":"x"}),
          ~s({"a":1.0,"b":"x"}),
          ~s({"a":1e0,"b":"x"}),
          ~s({"a":1,"a":2,"b":"x"}),
          ~s({"a":1,"b":"\\u0078"}),
          ~s({"a":1,"b":"x"}\n)
        ] do
      assert CanonicalJSON.decode_canonical(spelling) == {:error, :not_canonical}, spelling
    end
  end
end
