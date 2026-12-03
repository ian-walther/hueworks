defmodule HueworksWeb.OriginCheck do
  @moduledoc """
  Decides which browser origins may open the live socket in production.

  A page opened by the configured `url` host, `localhost`, a `.local` name, or a private,
  loopback, or link-local IP address is accepted. Every other origin is refused, so a page
  served from an outside name that happens to resolve to this server (DNS rebinding) cannot
  drive HueWorks.
  """

  @doc """
  Returns whether the socket accepts a connection from `origin`, a parsed `%URI{}`.
  """
  def allowed?(%URI{host: host}) when is_binary(host) do
    host
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
    |> String.downcase()
    |> allowed_host?()
  end

  def allowed?(_origin), do: false

  defp allowed_host?(""), do: false

  defp allowed_host?(host) do
    host == configured_host() or host == "localhost" or String.ends_with?(host, ".local") or
      private_address?(host)
  end

  defp configured_host do
    case HueworksWeb.Endpoint.config(:url)[:host] do
      host when is_binary(host) -> String.downcase(host)
      _other -> nil
    end
  end

  defp private_address?(host) do
    case host |> String.to_charlist() |> :inet.parse_strict_address() do
      {:ok, address} -> private_ip?(address)
      {:error, _reason} -> false
    end
  end

  defp private_ip?({10, _, _, _}), do: true
  defp private_ip?({172, second, _, _}) when second in 16..31, do: true
  defp private_ip?({192, 168, _, _}), do: true
  defp private_ip?({127, _, _, _}), do: true
  defp private_ip?({169, 254, _, _}), do: true
  defp private_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true

  defp private_ip?({first, _, _, _, _, _, _, _}) when Bitwise.band(first, 0xFE00) == 0xFC00,
    do: true

  defp private_ip?({first, _, _, _, _, _, _, _}) when Bitwise.band(first, 0xFFC0) == 0xFE80,
    do: true

  defp private_ip?(_address), do: false
end
