defmodule ExOS.Crypto do
  @moduledoc """
  Checks the BEAM crypto runtime before core opens its state or serves requests.
  """

  @spec check() :: :ok | {:error, {:crypto_not_post_quantum, atom()}}
  def check do
    check(:crypto.supports(), :crypto.info(), :erlang.system_info(:version))
  rescue
    ErlangError -> unavailable(:crypto)
  end

  @doc false
  def check(supports, info, erts) do
    # OTP 28.4 introduced ERTS 16.3. The OTP release alone only reports the major.
    cond do
      :mlkem768 not in Keyword.get(supports, :kems, []) -> unavailable(:mlkem768)
      :mldsa65 not in Keyword.get(supports, :public_keys, []) -> unavailable(:mldsa65)
      version(erts) < {16, 3} -> unavailable(:otp)
      openssl(info[:cryptolib_version_compiled]) < {3, 5} -> unavailable(:openssl_compiled)
      openssl(info[:cryptolib_version_linked]) < {3, 5} -> unavailable(:openssl_linked)
      true -> :ok
    end
  end

  defp unavailable(reason), do: {:error, {:crypto_not_post_quantum, reason}}

  defp openssl(~c"OpenSSL " ++ release), do: version(release)
  defp openssl(_), do: {0, 0}

  defp version(release) do
    case Regex.run(~r/\A(\d+)\.(\d+)(?:\.|$)/, to_string(release)) do
      [_, major, minor] -> {String.to_integer(major), String.to_integer(minor)}
      _ -> {0, 0}
    end
  end
end
