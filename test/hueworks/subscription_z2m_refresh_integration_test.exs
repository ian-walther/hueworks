defmodule Hueworks.Subscription.Z2MRefreshIntegrationTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{ImportRefresh, State}
  alias Hueworks.Schemas.Light
  alias Hueworks.Subscription.Z2MEventStream
  alias Hueworks.Subscription.Z2MEventStream.Connection
  alias Tortoise.Package

  setup context do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    owner = self()
    tasks = start_supervised!({Task.Supervisor, []})
    Task.Supervisor.start_child(tasks, fn -> accept(listener, tasks, owner) end)

    bridge =
      insert_bridge!(%{
        name: "Loopback MQTT",
        type: :z2m,
        host: "127.0.0.1",
        credentials: %{
          "broker_port" => port,
          "base_topic" => Map.get(context, :base_topic, "test")
        }
      })

    client_id = Connection.subscription_client_id(bridge.id)

    on_exit(fn ->
      if pid = registered(Tortoise.Connection, client_id),
        do: DynamicSupervisor.terminate_child(Hueworks.Mqtt.ConnectionSupervisor, pid)
    end)

    %{bridge: bridge, client_id: client_id, tasks: tasks}
  end

  @tag base_topic: "/zigbee2mqtt"
  test "a dropped MQTT connection subscribes exactly once and catches up on missed state",
       %{bridge: bridge, client_id: client_id, tasks: tasks} do
    owner = self()
    id = bridge.id

    start_supervised!(
      {ImportRefresh,
       task_supervisor: tasks,
       recover_on_start: false,
       observe_fun: fn bridge_id ->
         send(owner, {:snapshot, bridge_id})
         :ok
       end}
    )

    assert {:ok, pid} = Connection.start_link(bridge)
    # Tortoise starts clean, then requests persistent sessions. The third
    # connection resumes the subscription the second one established.
    for topics <- [[{"/zigbee2mqtt/#", 0}], [{"/zigbee2mqtt/#", 0}], :resumed] do
      assert_receive {:mqtt_ready, ^client_id, socket, ^topics}, 3_000
      assert_receive {:snapshot, ^id}, 1_000
      refute_receive {:extra_packet, _}, 100
      refute_received {:snapshot, _}
      assert pid == registered(Tortoise.Connection, client_id)
      if topics != :resumed, do: :gen_tcp.close(socket)
    end
  end

  test "an import replaces the live subscription but reads each device only once",
       %{bridge: bridge, client_id: client_id, tasks: tasks} do
    id = bridge.id
    light = Repo.insert!(%Light{name: "Strip", source: :z2m, source_id: "strip", bridge_id: id})
    light_id = light.id
    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")
    Phoenix.PubSub.subscribe(Hueworks.PubSub, "bridge_runtime_refresh")
    on_exit(fn -> send(Z2MEventStream, {:bridge_deleted, id}) end)

    send(Z2MEventStream, :retry_bootstrap)
    assert_receive {:mqtt_ready, ^client_id, socket, [{"test/#", 0}]}, 1_000
    send_state(socket, "OFF")
    assert_receive {:control_state, :light, ^light_id, %{power: :off}}, 1_000

    coordinator =
      start_supervised!({ImportRefresh, task_supervisor: tasks, recover_on_start: false})

    send(coordinator, {:bridge_import_applied, id})
    assert_receive {:mqtt_ready, ^client_id, _, [{"test/#", 0}]}, 1_000
    assert_receive {:get, "test/strip/get"}, 1_000
    assert_receive {:bridge_runtime_refresh, ^id, %{state: :ready}}, 3_000
    assert %{power: :on} = State.get(:light, light_id)
    refute_receive {:get, _}, 150
  end

  test "replacement waits for the old MQTT handler tree and loads new identities",
       %{bridge: bridge, client_id: client_id} do
    owner = self()

    light =
      Repo.insert!(%Light{name: "Strip", source: :z2m, source_id: "before", bridge_id: bridge.id})

    assert {:ok, first} = Connection.start_link(bridge)
    assert_receive {:mqtt_ready, ^client_id, _socket, [{"test/#", 0}]}, 1_000
    connection_tree = registered(Tortoise.Connection.Supervisor, client_id)
    {:ok, slow_child} = Supervisor.start_child(connection_tree, {__MODULE__.SlowChild, owner})
    on_exit(fn -> send(slow_child, :finish_shutdown) end)
    Repo.update!(Ecto.Changeset.change(light, source_id: "after"))
    task = Task.async(fn -> Connection.refresh(first, bridge) end)

    # A slow old handler must not be reused by the replacement connection.
    assert_receive {:stopping, ^slow_child}, 1_000
    assert Task.yield(task, 50) == nil
    send(slow_child, :finish_shutdown)
    assert {:ok, replacement} = Task.await(task, 2_000)
    assert replacement != first
    assert_receive {:mqtt_ready, ^client_id, socket, [{"test/#", 0}]}, 1_000
    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")

    :ok =
      :gen_tcp.send(
        socket,
        Package.encode(%Package.Publish{
          topic: "test/after",
          payload: ~s({"state":"ON","brightness":254}),
          qos: 0
        })
      )

    id = light.id
    assert_receive {:control_state, :light, ^id, %{power: :on, brightness: 100}}, 1_000
    assert %{brightness: 100} = State.get(:light, light.id)
    :ok = DynamicSupervisor.terminate_child(Hueworks.Mqtt.ConnectionSupervisor, replacement)
  end

  defp registered(module, id), do: GenServer.whereis(Tortoise.Registry.via_name(module, id))

  defmodule SlowChild do
    use GenServer
    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)
    @impl true
    def init(owner) do
      Process.flag(:trap_exit, true)
      {:ok, owner}
    end

    @impl true
    def terminate(_, owner) do
      send(owner, {:stopping, self()})
      receive do: (:finish_shutdown -> :ok)
    end
  end

  defp accept(listener, tasks, owner, sessions \\ MapSet.new()) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        %Package.Connect{client_id: id, clean_session: clean} = receive_packet(socket)
        resumed = not clean and MapSet.member?(sessions, id)
        sessions = if clean, do: MapSet.delete(sessions, id), else: MapSet.put(sessions, id)

        {:ok, child} =
          Task.Supervisor.start_child(tasks, fn ->
            receive do: (:start -> serve(socket, owner, id, resumed))
          end)

        :ok = :gen_tcp.controlling_process(socket, child)
        send(child, :start)
        accept(listener, tasks, owner, sessions)

      {:error, :closed} ->
        :ok
    end
  end

  defp serve(socket, owner, id, resumed) do
    connack = %Package.Connack{status: :accepted, session_present: resumed}
    :ok = :gen_tcp.send(socket, Package.encode(connack))
    topics = if resumed, do: :resumed, else: acknowledge_subscription(socket)
    send(owner, {:mqtt_ready, id, socket, topics})

    with {:ok, data} <- :gen_tcp.recv(socket, 0) do
      case Package.decode(data) do
        %Package.Publish{topic: "test/strip/get" = topic} ->
          send(owner, {:get, topic})
          send_state(socket, "ON")

        other ->
          send(owner, {:extra_packet, other})
      end
    end
  end

  defp send_state(socket, power) do
    payload = Jason.encode!(%{state: power})

    :ok =
      :gen_tcp.send(
        socket,
        Package.encode(%Package.Publish{topic: "test/strip", payload: payload, qos: 0})
      )
  end

  defp acknowledge_subscription(socket) do
    %Package.Subscribe{identifier: identifier, topics: topics} = receive_packet(socket)

    :ok =
      :gen_tcp.send(
        socket,
        Package.encode(%Package.Suback{
          identifier: identifier,
          acks: Enum.map(topics, fn _ -> {:ok, 0} end)
        })
      )

    topics
  end

  defp receive_packet(socket) do
    {:ok, header} = :gen_tcp.recv(socket, 1, 2_000)
    {encoded_size, size} = receive_length(socket, 1, 0, <<>>)
    {:ok, body} = :gen_tcp.recv(socket, size, 2_000)
    Package.decode(header <> encoded_size <> body)
  end

  defp receive_length(socket, multiplier, size, encoded) do
    {:ok, <<more::1, digit::7>> = byte} = :gen_tcp.recv(socket, 1, 2_000)
    size = size + digit * multiplier

    if more == 0,
      do: {encoded <> byte, size},
      else: receive_length(socket, multiplier * 128, size, encoded <> byte)
  end
end
