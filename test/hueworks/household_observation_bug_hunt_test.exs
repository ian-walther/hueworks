defmodule Hueworks.HouseholdObservationBugHuntTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.{Api, Color}
  alias Hueworks.Control.{Bootstrap, GroupState, Indexes, State}
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeKit.ValueStore
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}
  alias Hueworks.Subscription.HomeAssistantEventStream.Connection
  alias Hueworks.Subscription.HueEventStream.Mapper
  alias Hueworks.Subscription.Z2MEventStream.Connection.Handler

  test "HH-OBS-1: a live member cannot suppress a direct HA snapshot during reconnect" do
    {bridge, group, [left, right]} = pair(:ha)
    {:ok, stream} = Connection.handle_connect(nil, %{bridge: bridge})
    stream = report(stream, group, "off")
    assert homekit_power(group) == {:ok, false}

    get = fn _, _, _ ->
      report(stream, left, "on")
      snapshot_response([{group, "on", %{}}, {left, "off", %{}}, {right, "on", %{}}])
    end

    assert :ok = Bootstrap.HomeAssistant.run(bridge, http_get: get)
    assert State.get(:light, left.id).power == :on
    assert State.get(:light, right.id).power == :on
    assert State.group_report(group.id) == %{power: :on}
    assert homekit_power(group) == {:ok, true}
  end

  test "a newer group frame supersedes the snapshot report, not its member readings" do
    {bridge, group, [left, right]} = pair(:ha)
    {:ok, stream} = Connection.handle_connect(nil, %{bridge: bridge})

    get = fn _, _, _ ->
      report(stream, group, "on")
      send(self(), {:live, State.observed_at(:group_report, group.id)})

      snapshot_response([
        {group, "off", %{brightness: 51}},
        {left, "on", %{brightness: 153}},
        {right, "on", %{brightness: 204}}
      ])
    end

    assert :ok = Bootstrap.HomeAssistant.run(bridge, http_get: get)
    assert_received {:live, timestamp}
    assert State.observed_at(:group_report, group.id) == timestamp
    assert State.group_report(group.id) == %{power: :on}
    assert State.get(:group, group.id) == %{power: :on, brightness: 70}
  end

  test "a superseded group-only snapshot does not republish an old projection" do
    {bridge, group, [left, _]} = pair(:ha)
    {:ok, stream} = Connection.handle_connect(nil, %{bridge: bridge})
    stream = report(stream, left, "on")
    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")

    get = fn _, _, _ ->
      report(stream, group, "off")
      snapshot_response([{group, "on", %{brightness: 153}}])
    end

    assert :ok = Bootstrap.HomeAssistant.run(bridge, http_get: get)
    assert_received {:control_state, :group, _, %{power: :off}}
    refute_received {:control_state, _, _, _}
    assert State.group_report(group.id) == %{power: :off}
  end

  defp snapshot_response(entries) do
    rows =
      for {entity, power, attrs} <- entries,
          do: %{entity_id: entity.source_id, state: power, attributes: attrs}

    {:ok, %HTTPoison.Response{status_code: 200, body: Jason.encode!(rows)}}
  end

  test "HH-OBS-1: an HA group report followed by its member reports follows the direct report" do
    {bridge, group, [left, right]} = pair(:ha)
    {:ok, stream} = Connection.handle_connect(nil, %{bridge: bridge})
    stream = stream |> report(left, "on") |> report(right, "on") |> report(group, "on")
    assert homekit_power(group) == {:ok, true}

    stream |> report(group, "off") |> report(left, "off") |> report(right, "off")

    assert %{power: :off} = GroupState.derive_from_light_ids([left.id, right.id])
    assert homekit_power(group) == {:ok, false}
  end

  test "an HA group frame takes precedence regardless of arrival order and publishes once" do
    {bridge, group, [left, right]} = pair(:ha)
    {:ok, stream} = Connection.handle_connect(nil, %{bridge: bridge})
    stream = report(stream, group, "on")
    assert homekit_power(group) == {:ok, true}
    assert State.get(:light, left.id) == nil
    stream = stream |> report(left, "off") |> report(right, "off")
    assert homekit_power(group) == {:ok, true}
    assert %{power: :off} = GroupState.derive_from_light_ids([left.id, right.id])

    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")
    id = group.id
    report(stream, group, "off")
    assert_received {:control_state, :group, ^id, %{power: :off}}
    refute_received {:control_state, :group, ^id, _}
  end

  test "HH-OBS-2: a Hue group loses its old temperature once all members have changed and disagree" do
    {stream, group, left, right} = hue_pair()
    white(stream, left, 370)
    white(stream, right, 370)
    assert %{kelvin: original} = State.get(:group, group.id)

    white(stream, left, 286)
    white(stream, right, 222)

    for lamp <- [left, right], do: assert(State.get(:light, lamp.id).kelvin != original)
    assert GroupState.derive_from_light_ids([left.id, right.id]) == %{power: :on}
    refute Map.has_key?(State.get(:group, group.id), :kelvin)
    white(stream, left, 222)
    assert %{kelvin: 4505} = State.get(:group, group.id)
  end

  test "a member updates overlapping groups but cannot turn an incomplete group off" do
    {bridge, group, [left, right]} = pair(:ha)

    partial =
      Repo.insert!(%Group{
        name: "Other",
        source: :ha,
        source_id: "light.more",
        bridge_id: bridge.id,
        metadata: %{"members" => [left.source_id, "light.untracked"]}
      })

    {:ok, stream} = Connection.handle_connect(nil, %{bridge: bridge})

    stream
    |> report(right, "off")
    |> report(left, "on")
    |> report(left, "unavailable")
    |> report(left, "off")

    assert %{power: :off} = State.get(:group, group.id)
    assert %{power: :on} = State.get(:group, partial.id)
  end

  test "a group drops conflicting XY, not a remembered color on a sparse off report" do
    {_stream, group, left, right} = hue_pair()
    ids = [left.id, right.id]
    for id <- ids, do: State.put(:light, id, %{power: :on, x: 0.2, y: 0.4})
    State.project_group(group.id, ids, true)
    State.put(:group, group.id, %{power: :off})
    assert %{power: :off, x: 0.2} = State.get(:group, group.id)
    State.put(:light, right.id, %{x: 0.5, y: 0.3})
    State.project_group(group.id, ids, true)
    assert State.get(:group, group.id) == %{power: :off}
  end

  test "an on/off member cannot conceal a real color conflict or manufacture one" do
    {_stream, group, left, right} = hue_pair()

    relay =
      Repo.insert!(%Light{source: :hue, source_id: "6", bridge_id: group.bridge_id, name: "Plug"})

    ids = [left.id, right.id, relay.id]
    for lamp <- [left, right], do: State.put(:light, lamp.id, %{power: :on, kelvin: 2700})
    State.project_group(group.id, ids, true)
    State.put(:light, relay.id, %{power: :on})
    State.project_group(group.id, ids, true)
    assert State.get(:group, group.id).kelvin == 2700
    State.put(:light, left.id, %{kelvin: 4000})
    State.put(:light, right.id, %{kelvin: 5000})
    State.project_group(group.id, ids, true)
    refute Map.has_key?(State.get(:group, group.id), :kelvin)
    State.put(:group, group.id, %{kelvin: 3500})
    State.project_group(group.id, ids, true)
    assert State.get(:group, group.id).kelvin == 3500
  end

  test "HH-OBS-3: diagnostics do not label member-derived data as a Hue bridge group report" do
    {stream, group, left, right} = hue_pair()
    white(stream, left, 370)
    white(stream, right, 370)

    assert {:ok, result} = Api.group(group.id)
    assert result.physical_state != nil
    assert Map.get(result, :bridge_reported_state) in [nil, %{}]
  end

  test "a real HA group frame stays distinguishable from its members without fabricating events" do
    {bridge, group, [left, right]} = pair(:ha)
    {:ok, stream} = Connection.handle_connect(nil, %{bridge: bridge})
    stream = stream |> report(left, "on") |> report(right, "on")
    Phoenix.PubSub.subscribe(Hueworks.PubSub, "control_state")
    report(stream, group, "off")
    assert {:ok, view} = Api.group(group.id)
    assert view.bridge_reported_state == %{"power" => "off"}
    assert view.member_derived_state == %{"power" => "on"}
    assert view.physical_state == %{"power" => "off"}
    assert homekit_power(group) == {:ok, false}
    assert Messages.switch_state_payload(Messages.observed_state(:group, group)) == "OFF"
    assert_received {:control_state, :group, _, %{power: :off}}
    refute_received {:control_state, _, _, _}
  end

  test "a Hue grouped light wins for reported fields, with missing color supplied by its bulbs" do
    {stream, group, left, right} = hue_pair()

    Mapper.handle_resource(
      %{
        "type" => "grouped_light",
        "id_v1" => "/groups/3",
        "on" => %{"on" => true},
        "dimming" => %{"brightness" => 40}
      },
      stream
    )

    for light <- [left, right] do
      Mapper.handle_resource(
        %{
          "type" => "light",
          "id_v1" => "/lights/#{light.source_id}",
          "on" => %{"on" => true},
          "dimming" => %{"brightness" => 75},
          "color_temperature" => %{"mirek" => 400, "mirek_valid" => true}
        },
        stream
      )
    end

    assert %{brightness: 75, kelvin: 2500} = State.get(:light, left.id)
    assert %{brightness: 40, kelvin: 2500} = State.get(:group, group.id)
    assert State.group_report(group.id) == %{power: :on, brightness: 40}

    assert {:ok, 40} =
             ValueStore.get_value(kind: :group, id: group.id, characteristic: :brightness)

    assert %{brightness: 40} =
             HueworksWeb.LightsLive.DisplayState.build_group_state([group])[group.id]

    assert %{"brightness" => 40} = Messages.light_state_payload(:group, group)

    assert {:ok,
            %{physical_state: %{"brightness" => 40}, member_derived_state: %{"brightness" => 75}}} =
             Api.group(group.id)

    white(stream, left, 222)
    refute Map.has_key?(State.get(:group, group.id), :kelvin)
    assert State.get(:group, group.id).brightness == 40
  end

  test "Hue reconnect refreshes power but cannot confirm or replace a prior direct group level" do
    {bridge, group, lamps} = pair(:hue)
    stream = Indexes.observation_indexes(bridge.id, :hue)
    State.put(:group, group.id, %{power: :off, brightness: 40})

    # The level changed while the event stream was disconnected. The v1
    # action is a command, even when it happens to agree with the bulbs.
    get = fn url, _, _ ->
      body =
        case URI.parse(url).path |> Path.basename() do
          "lights" -> Map.new(lamps, &{&1.source_id, %{state: %{on: true, bri: 191}}})
          "groups" -> %{group.source_id => %{state: %{any_on: true}, action: %{bri: 191}}}
        end

      {:ok, %HTTPoison.Response{status_code: 200, body: Jason.encode!(body)}}
    end

    assert :ok = Bootstrap.Hue.run(bridge, http_get: get)
    assert {:ok, view} = Api.group(group.id)
    assert view.bridge_reported_state == %{"power" => "on", "brightness" => 40}
    assert view.physical_state == view.bridge_reported_state
    assert view.member_derived_state == %{"power" => "on", "brightness" => 75}

    Mapper.handle_resource(
      %{
        "type" => "grouped_light",
        "id_v1" => "/groups/#{group.source_id}",
        "dimming" => %{"brightness" => 75}
      },
      stream
    )

    assert %{power: :on, brightness: 75} = State.get(:group, group.id)
  end

  test "a direct color wins over a different member mode, including after a sparse report" do
    {stream, group, left, right} = hue_pair()
    white(stream, left, 370)
    white(stream, right, 370)
    GroupState.refresh_group(stream, group.source_id, report: %{x: 0.3, y: 0.4})
    GroupState.refresh_group(stream, group.source_id, report: %{brightness: 22})
    white(stream, right, 222)
    assert State.get(:group, group.id) == %{power: :on, brightness: 22, x: 0.3, y: 0.4}
    GroupState.refresh_group(stream, group.source_id, report: %{kelvin: 2500})
    white(stream, left, 222)
    assert State.get(:group, group.id) == %{power: :on, brightness: 22, kelvin: 2500}
  end

  test "sparse Hue reports never absorb derived color or superseded snapshot data" do
    {stream, group, left, right} = hue_pair()
    before = State.report_version(:group, group.id)
    white(stream, left, 370)
    white(stream, right, 370)
    State.put(:group, group.id, %{power: :on, brightness: 65})
    State.put(:group, group.id, %{brightness: 40})
    assert {:ok, direct} = Api.group(group.id)
    assert direct.bridge_reported_at
    white(stream, right, 286)

    assert :superseded =
             State.put_if_unobserved_since(:group, group.id, %{brightness: 90}, before)

    assert {:ok, view} = Api.group(group.id)
    assert view.bridge_reported_state == %{"power" => "on", "brightness" => 40}
    assert view.bridge_reported_at == direct.bridge_reported_at
    assert view.member_derived_state == %{"power" => "on"}
  end

  test "HH-Z2M-1: a Zigbee2MQTT hue/saturation change without redundant xy replaces previous white" do
    bridge =
      insert_bridge!(%{
        type: :z2m,
        name: "Zigbee",
        host: "mqtt.invalid",
        credentials: %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883}
      })

    area = Repo.insert!(%Area{name: "Kitchen"})

    strip =
      Repo.insert!(%Light{
        source: :z2m,
        source_id: "strip",
        name: "Strip",
        area_id: area.id,
        bridge_id: bridge.id,
        supports_color: true,
        supports_temp: true
      })

    {:ok, stream} = Handler.init([bridge.id, "zigbee2mqtt"])
    topic = ["zigbee2mqtt", "strip"]

    {:ok, stream} =
      Handler.handle_message(
        topic,
        Jason.encode!(%{state: "ON", color_mode: "color_temp", color_temp: 400}),
        stream
      )

    assert %{kelvin: 2500} = State.get(:light, strip.id)

    blue = %{state: "ON", color_mode: "hs", color: %{hue: 240, saturation: 100}}
    {:ok, _} = Handler.handle_message(topic, Jason.encode!(blue), stream)
    {x, y} = Color.hs_to_xy(240, 100)
    actual = State.get(:light, strip.id)
    assert %{x: ^x, y: ^y} = actual
    refute Map.has_key?(actual, :kelvin)
  end

  defp homekit_power(group),
    do: ValueStore.get_value(kind: :group, id: group.id, characteristic: :on)

  defp report(stream, entity, power) do
    event = %{
      event_type: "state_changed",
      data: %{entity_id: entity.source_id, new_state: %{state: power, attributes: %{}}}
    }

    {:ok, next} =
      Connection.handle_frame({:text, Jason.encode!(%{type: "event", event: event})}, stream)

    next
  end

  defp white(stream, light, mirek) do
    Mapper.handle_resource(
      %{
        "type" => "light",
        "id_v1" => "/lights/#{light.source_id}",
        "on" => %{"on" => true},
        "color_temperature" => %{"mirek" => mirek, "mirek_valid" => true}
      },
      stream
    )
  end

  defp hue_pair do
    {bridge, group, [left, right]} = pair(:hue)
    stream = Indexes.observation_indexes(bridge.id, :hue)

    {stream, group, left, right}
  end

  defp pair(source) do
    area = Repo.insert!(%Area{name: "Office"})
    credentials = if source == :ha, do: %{"token" => "test"}, else: %{"api_key" => "test"}

    bridge =
      insert_bridge!(%{type: source, name: "Hub", host: "hub.invalid", credentials: credentials})

    lamps =
      for {id, name} <- [{"1", "left"}, {"2", "right"}] do
        Repo.insert!(%Light{
          name: name,
          source: source,
          source_id: if(source == :ha, do: "light." <> name, else: id),
          bridge_id: bridge.id,
          area_id: area.id,
          supports_temp: true
        })
      end

    group =
      Repo.insert!(%Group{
        name: "Pair",
        source: source,
        source_id: if(source == :ha, do: "light.pair", else: "3"),
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        metadata: %{"members" => Enum.map(lamps, & &1.source_id)}
      })

    for lamp <- lamps, do: Repo.insert!(%GroupLight{group_id: group.id, light_id: lamp.id})
    {bridge, group, lamps}
  end
end
