defmodule HueworksWeb.OriginCheckTest do
  use ExUnit.Case, async: true

  alias HueworksWeb.OriginCheck

  defp allowed?(origin), do: origin |> URI.parse() |> OriginCheck.allowed?()

  test "private, loopback, and link-local addresses are accepted at their range edges" do
    for origin <- [
          "http://172.16.0.1:4000",
          "http://172.31.255.255:4000",
          "http://127.0.0.1:4000",
          "http://169.254.10.20:4000",
          "http://[::1]:4000",
          "http://[fd12:3456::1]:4000",
          "http://[fe80::1]:4000"
        ] do
      assert allowed?(origin), origin
    end
  end

  test "public addresses and lookalike names are refused" do
    for origin <- [
          "http://172.15.0.1:4000",
          "http://172.32.0.1:4000",
          "http://8.8.8.8:4000",
          "http://[2001:db8::1]:4000",
          "http://local:4000",
          "http://evil.example/hueworks.local",
          "null"
        ] do
      refute allowed?(origin), origin
    end
  end

  test "the configured host and .local names are matched without regard to case" do
    assert allowed?("http://LOCALHOST:4002")
    assert allowed?("https://HueWorks.Local")
  end
end
