defmodule Hueworks.Control.StateTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{ImportRefresh, State}

  test "putting xy state clears stale kelvin" do
    _ = State.put(:light, 10_001, %{power: :on, brightness: 55, kelvin: 3200})
    _ = State.put(:light, 10_001, %{x: 0.2211, y: 0.3322})

    state = State.get(:light, 10_001)

    assert state[:power] == :on
    assert state[:brightness] == 55
    assert state[:x] == 0.2211
    assert state[:y] == 0.3322
    refute Map.has_key?(state, :kelvin)
  end

  test "putting kelvin state clears stale xy" do
    _ = State.put(:light, 10_002, %{power: :on, brightness: 60, x: 0.2, y: 0.3})
    _ = State.put(:light, 10_002, %{kelvin: 3100})

    state = State.get(:light, 10_002)

    assert state[:power] == :on
    assert state[:brightness] == 60
    assert state[:kelvin] == 3100
    refute Map.has_key?(state, :x)
    refute Map.has_key?(state, :y)
  end

  test "physical power off keeps last-known levels" do
    _ = State.put(:light, 10_004, %{power: :on, brightness: 60, kelvin: 3100})
    _ = State.put(:light, 10_004, %{power: :off})

    assert State.get(:light, 10_004) == %{power: :off, brightness: 60, kelvin: 3100}
  end

  test "an empty put is no observation" do
    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")

    assert State.put(:light, 10_005, %{}) == %{}
    assert State.get(:light, 10_005) == nil
    assert State.observation_version(:light, 10_005) == nil

    State.put(:light, 10_005, %{power: :on})
    assert_receive {:control_state, :light, 10_005, %{power: :on}}
    version = State.observation_version(:light, 10_005)

    assert State.put(:light, 10_005, %{}) == %{power: :on}
    assert State.observation_version(:light, 10_005) == version
    refute_receive {:control_state, :light, 10_005, _state}
  end

  test "snapshot writes compare opaque observation versions and only publish accepted observations" do
    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")
    assert State.observation_version(:light, 10_007) == nil

    assert {:ok, %{brightness: 10}} =
             State.put_if_unobserved_since(:light, 10_007, %{brightness: 10}, nil)

    first = State.observation_version(:light, 10_007)
    assert is_reference(first)
    assert_receive {:control_state, :light, 10_007, %{brightness: 10}}
    State.put(:light, 10_007, %{brightness: 80})
    assert_receive {:control_state, :light, 10_007, %{brightness: 80}}
    second = State.observation_version(:light, 10_007)
    assert first != second
    assert :superseded = State.put_if_unobserved_since(:light, 10_007, %{brightness: 25}, first)
    refute_receive {:control_state, :light, 10_007, _}
    assert %{brightness: 80} = State.get(:light, 10_007)
    assert %DateTime{} = State.observed_at(:light, 10_007)
  end

  test "put canonicalizes state keys at the physical-state boundary" do
    assert State.put(:light, 10_006, %{"power" => "off", "brightness" => 25}) == %{
             power: :off,
             brightness: 25
           }
  end

  describe "physical refresh" do
    setup do
      bridge =
        insert_bridge!(%{
          type: :hue,
          name: "Studio",
          host: "hue.invalid",
          credentials: %{"api_key" => "test"},
          import_complete: true
        })

      owner = self()
      Phoenix.PubSub.subscribe(Hueworks.PubSub, "bridge_runtime_refresh")

      start_observer!(fn id ->
        send(owner, {:bootstrap_started, id, self()})
        receive do: (:finish -> :ok)
      end)

      %{id: bridge.id}
    end

    test "repeated requests join a running snapshot", %{id: id} do
      :ok = State.refresh()
      assert_receive {:bootstrap_started, ^id, worker}
      :ok = State.refresh()
      assert %{state: :refreshing} = ImportRefresh.status(id)
      send(worker, :finish)
      assert_receive {:bridge_runtime_refresh, ^id, %{state: :ready}}
      refute_received {:bootstrap_started, _, _}
    end

    test "a State restart requests fresh readings without blocking writes", %{id: id} do
      Process.exit(Process.whereis(State), :kill)
      assert_receive {:bootstrap_started, ^id, worker}, 1_000
      task = Task.async(fn -> State.put(:light, 10_003, %{power: :off, brightness: 1}) end)
      assert %{power: :off, brightness: 1} == Task.await(task, 500)
      send(worker, :finish)
      assert_receive {:bridge_runtime_refresh, ^id, %{state: :ready}}
    end
  end
end
