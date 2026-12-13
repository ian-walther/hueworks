defmodule Hueworks.Control.Z2MDispatchTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{DesiredState, DispatchReceipt, Executor, Group, Light, Planner, State}
  alias Hueworks.ExtendedWarmProfiles
  alias Hueworks.Kelvin.ExtendedWarm
  alias Hueworks.Subscription.Z2MEventStream.Connection.Handler
  alias Hueworks.Repo
  alias Hueworks.Schemas.Group, as: GroupSchema
  alias Hueworks.Schemas.Light, as: LightSchema
  alias Hueworks.Schemas.Area

  import Hueworks.ExtendedWarmFixtures

  setup do
    original_tortoise = Application.get_env(:hueworks, :z2m_tortoise_module)
    original_supervisor = Application.get_env(:hueworks, :z2m_tortoise_supervisor_module)
    original_connection = Application.get_env(:hueworks, :z2m_tortoise_connection_module)
    original_sink = Application.get_env(:hueworks, :z2m_publish_sink)

    Application.put_env(:hueworks, :z2m_tortoise_module, __MODULE__.TortoiseStub)
    Application.put_env(:hueworks, :z2m_tortoise_supervisor_module, __MODULE__.SupervisorStub)
    Application.put_env(:hueworks, :z2m_tortoise_connection_module, __MODULE__.ConnectionStub)
    Application.put_env(:hueworks, :z2m_publish_sink, self())

    on_exit(fn ->
      restore_app_env(:hueworks, :z2m_tortoise_module, original_tortoise)
      restore_app_env(:hueworks, :z2m_tortoise_supervisor_module, original_supervisor)
      restore_app_env(:hueworks, :z2m_tortoise_connection_module, original_connection)
      restore_app_env(:hueworks, :z2m_publish_sink, original_sink)
    end)

    :ok
  end

  test "Light.dispatch_state publishes z2m set topic" do
    area = Repo.insert!(%Area{name: "Kitchen"})

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "10.0.0.60",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883},
        enabled: true
      })

    light =
      Repo.insert!(%LightSchema{
        name: "Strip",
        source: :z2m,
        source_id: "kitchen_strip",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    assert {:ok, %DispatchReceipt{}} =
             Light.dispatch_state(light, %{power: :on, brightness: 50, kelvin: 4000})

    assert_receive {:published, client_id, "zigbee2mqtt/kitchen_strip/set", payload, [qos: 0]}
    assert client_id == "hwz2mc#{bridge.id}-test"

    decoded = Jason.decode!(payload)
    assert decoded["state"] == "ON"
    assert decoded["brightness"] == 127
    assert decoded["color_temp"] == 250
  end

  test "Group.dispatch_state publishes z2m set topic" do
    area = Repo.insert!(%Area{name: "Main"})

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "10.0.0.61",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883},
        enabled: true
      })

    group =
      Repo.insert!(%GroupSchema{
        name: "Main Group",
        source: :z2m,
        source_id: "main_group",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    assert {:ok, %DispatchReceipt{}} = Group.dispatch_state(group, %{power: :on, brightness: 30})

    assert_receive {:published, _client_id, "zigbee2mqtt/main_group/set", payload, [qos: 0]}

    decoded = Jason.decode!(payload)
    assert decoded["state"] == "ON"
    assert decoded["brightness"] == 76
  end

  test "empty desired state does not publish a z2m command" do
    area = Repo.insert!(%Area{name: "No-op"})

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "10.0.0.63",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883},
        enabled: true
      })

    light =
      Repo.insert!(%LightSchema{
        name: "No-op Strip",
        source: :z2m,
        source_id: "noop_strip",
        bridge_id: bridge.id,
        area_id: area.id
      })

    assert :ok = Light.dispatch_state(light, %{})
    refute_receive {:published, _client_id, _topic, _payload, _opts}
  end

  test "planner/executor publishes color-mode payload for extended low kelvin on z2m light" do
    original_enabled = Application.get_env(:hueworks, :control_executor_enabled)
    Application.put_env(:hueworks, :control_executor_enabled, true)

    on_exit(fn ->
      restore_app_env(:hueworks, :control_executor_enabled, original_enabled)
    end)

    if :ets.whereis(:hueworks_desired_state) != :undefined do
      :ets.delete_all_objects(:hueworks_desired_state)
    end

    area = Repo.insert!(%Area{name: "Kitchen"})
    profile = insert_warm_profile!(2000, 2700)

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "10.0.0.62",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883},
        enabled: true
      })

    light =
      Repo.insert!(%LightSchema{
        name: "Strip",
        source: :z2m,
        source_id: "kitchen_strip",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_color: true,
        supports_temp: true,
        extended_warm_profile_id: profile.id,
        actual_min_kelvin: 2700,
        actual_max_kelvin: 6500,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    desired = %{power: :on, kelvin: 2000}
    DesiredState.put(:light, light.id, desired)
    diff = %{{:light, light.id} => desired}

    plan = Planner.plan_area(area.id, diff)
    light_id = light.id
    assert [%{type: :light, id: ^light_id, desired: %{kelvin: 2000}}] = plan

    server = {:global, {:z2m_extended_executor, self()}}
    {:ok, _pid} = start_supervised({Executor, name: server})

    assert :ok == Executor.enqueue(plan, server: server)
    _ = Executor.tick(server, force: true)

    assert_receive {:published, _client_id, "zigbee2mqtt/kitchen_strip/set", payload, [qos: 0]}

    decoded = Jason.decode!(payload)
    assert decoded["state"] == "ON"
    assert decoded["color"] == %{"x" => 0.50625, "y" => 0.42875}
    refute Map.has_key?(decoded, "color_temp")
  end

  test "a profile edit sends one group command and both members' first echoes settle, even when hidden" do
    server = {:global, {:z2m_group_extended_executor, self()}}
    start_supervised!({Executor, name: server, max_retries: 0})
    original_enabled = Application.get_env(:hueworks, :control_executor_enabled)
    original_server = Application.get_env(:hueworks, :control_executor_server)
    Application.put_env(:hueworks, :control_executor_enabled, true)
    Application.put_env(:hueworks, :control_executor_server, server)

    on_exit(fn ->
      restore_app_env(:hueworks, :control_executor_enabled, original_enabled)
      restore_app_env(:hueworks, :control_executor_server, original_server)
    end)

    area = Repo.insert!(%Area{name: "Counter"})
    profile = insert_warm_profile!(2000, 2700)

    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Z2M",
        host: "10.0.0.64",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883},
        enabled: true
      })

    attrs = %{
      source: :z2m,
      bridge_id: bridge.id,
      area_id: area.id,
      supports_color: true,
      supports_temp: true,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500,
      extended_warm_profile_id: profile.id
    }

    lights =
      for {name, enabled} <- [{"strip_a", false}, {"strip_b", true}] do
        Repo.insert!(
          struct(LightSchema, Map.merge(attrs, %{name: name, source_id: name, enabled: enabled}))
        )
      end

    group =
      Repo.insert!(struct(GroupSchema, Map.merge(attrs, %{name: "strips", source_id: "strips"})))

    Enum.each(
      lights,
      &Repo.insert!(%Hueworks.Schemas.GroupLight{group_id: group.id, light_id: &1.id})
    )

    desired = %{power: :on, kelvin: 2200}
    Enum.each(lights, &DesiredState.put(:light, &1.id, desired))

    diff = Map.new(lights, &{{:light, &1.id}, desired})
    plan = Planner.plan_area(area.id, diff)
    group_id = group.id
    assert [%{type: :group, id: ^group_id}] = plan

    {:ok, handler} = Handler.init([bridge.id, "zigbee2mqtt"])
    assert :ok == Executor.enqueue(plan, server: server)
    _ = Executor.tick(server, force: true)

    assert_receive {:published, _client_id, "zigbee2mqtt/strips/set", payload, [qos: 0]}
    assert Jason.decode!(payload)["color"] == %{"x" => 0.49275, "y" => 0.437168}

    echo_members(handler, lights, payload)
    assert Planner.plan_area(area.id, diff) == []

    {:ok, tuned} = ExtendedWarmProfiles.update_profile(profile, %{bend: -0.02})
    Executor.tick(server, force: true)

    assert_receive {:published, _client_id, "zigbee2mqtt/strips/set", edited, [qos: 0]}
    {x, y} = ExtendedWarm.xy(tuned, 2200)
    assert Jason.decode!(edited)["color"] == %{"x" => x, "y" => y}

    echo_members(handler, lights, edited)
    assert Planner.plan_area(area.id, diff) == []
    refute_received {:published, _, _, _, _}
  end

  defp echo_members(handler, lights, payload) do
    echo = payload |> Jason.decode!() |> Map.put("color_mode", "xy") |> Jason.encode!()

    Enum.reduce(lights, handler, fn light, state ->
      {:ok, updated} = Handler.handle_message(["zigbee2mqtt", light.source_id], echo, state)
      assert %{kelvin: 2200} = State.get(:light, light.id)
      updated
    end)
  end

  defmodule TortoiseStub do
    def publish(client_id, topic, payload, opts) do
      send(
        Application.fetch_env!(:hueworks, :z2m_publish_sink),
        {:published, client_id, topic, payload, opts}
      )

      :ok
    end
  end

  defmodule SupervisorStub do
    def start_child(_opts), do: {:ok, self()}
  end

  defmodule ConnectionStub do
    def connection(_client_id, _opts), do: {:ok, {:tcp, :socket}}
  end
end
