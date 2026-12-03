defmodule Hueworks.Mqtt.ConnectionSupervisorTest do
  use ExUnit.Case, async: false

  alias Hueworks.Mqtt.ConnectionSupervisor

  @moduletag capture_log: true

  test "a refused connection stops once, is not restarted, and leaves no child behind" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    owner = self()
    spawn_link(fn -> refuse_connects(listener, owner) end)

    before = DynamicSupervisor.count_children(ConnectionSupervisor).active

    assert {:ok, pid} =
             ConnectionSupervisor.start_child(
               client_id: "hw-supervisor-test-#{System.unique_integer([:positive])}",
               handler: {Tortoise.Handler.Default, []},
               server: {Tortoise.Transport.Tcp, host: ~c"127.0.0.1", port: port}
             )

    monitor = Process.monitor(pid)
    assert_receive {:refused, 1}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1_000

    # Nothing restarts it: the broker sees no second CONNECT, and the child is gone.
    refute_receive {:refused, 2}, 500
    assert DynamicSupervisor.count_children(ConnectionSupervisor).active == before
  end

  defp refuse_connects(listener, owner, attempt \\ 1) do
    case :gen_tcp.accept(listener, 2_000) do
      {:ok, socket} ->
        _ = :gen_tcp.recv(socket, 0, 1_000)
        # CONNACK, return code 5: not authorized.
        :ok = :gen_tcp.send(socket, <<0x20, 0x02, 0x00, 0x05>>)
        send(owner, {:refused, attempt})
        refuse_connects(listener, owner, attempt + 1)

      {:error, _} ->
        :ok
    end
  end
end
