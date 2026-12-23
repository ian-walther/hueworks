defmodule Hueworks.HouseholdStartupBugHuntTest do
  use ExUnit.Case, async: false

  test "HH-BOOT-1: the documented offline mode can construct the mDNS table without opening sockets" do
    path = Path.expand("../../config/runtime.exs", __DIR__)
    original = System.get_env("HUEWORKS_RUNTIME_IO_DISABLED")

    on_exit(fn ->
      if original,
        do: System.put_env("HUEWORKS_RUNTIME_IO_DISABLED", original),
        else: System.delete_env("HUEWORKS_RUNTIME_IO_DISABLED")
    end)

    build = fn opts -> opts |> MdnsLite.Options.new() |> MdnsLite.Table.Builder.from_options() end
    System.delete_env("HUEWORKS_RUNTIME_IO_DISABLED")
    assert [_ | _] = build.(Config.Reader.read!(path, env: :dev)[:mdns_lite])

    System.put_env("HUEWORKS_RUNTIME_IO_DISABLED", "true")
    opts = Config.Reader.read!(path, env: :dev)
    assert opts[:hueworks][:runtime_io_disabled]
    assert is_list(build.(opts[:mdns_lite]))
    assert opts[:mdns_lite][:skip_udp] == true
  end
end
