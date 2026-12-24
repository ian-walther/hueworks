defmodule Hueworks.HouseholdImportBugHuntTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{DesiredState, GroupState, Indexes, State}
  alias Hueworks.HomeAssistant.Export.Messages
  alias Hueworks.HomeKit.{AccessoryGraph, Bridge, ValueStore}
  alias Hueworks.{Bridges, Groups, Import}
  alias Hueworks.Import.Normalize.{HomeAssistant, Hue}
  alias Hueworks.Import.{NormalizeFromDb, Plan, ReimportPlan, ReviewPlan}
  alias Hueworks.Schemas.{Area, BridgeImport, Group, Light}
  alias HueworksWeb.LightsLive.DisplayState

  setup do
    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hub",
        host: "hue.invalid",
        credentials: %{"api_key" => "test"}
      })

    incoming = inventory(bridge, ["1"])
    assert {:ok, %{bridge: saved}} = review(bridge, incoming, Plan.build_default(incoming))
    group = Repo.get_by!(Group, bridge_id: saved.id, source_id: "7")
    refute group.supports_color
    %{bridge: saved, group: group}
  end

  test "HH-IMPORT-1: adding an existing color bulb to a Hue group updates its live HomeKit controls",
       %{
         bridge: bridge,
         group: group
       } do
    for key <- [:homekit_hap_module, :homekit_pairing_state_module] do
      previous = Application.get_env(:hueworks, key)
      Application.put_env(:hueworks, key, __MODULE__.PairedTransport)
      on_exit(fn -> restore_app_env(:hueworks, key, previous) end)
    end

    group |> Ecto.Changeset.change(homekit_export_mode: :light) |> Repo.update!()
    start_supervised!(Bridge)
    assert %{running?: true, topology_hash: before} = Bridge.status()

    original_ids = control_ids()
    assert %{"25" => _, "8" => _} = original_ids
    refute Map.has_key?(original_ids, "13")

    incoming = inventory(bridge, ["1", "2"])
    assert {:ok, _} = review(bridge, incoming, reimport_plan(bridge, incoming))
    assert Repo.get!(Group, group.id).supports_color

    {:ok, _server, topology} = AccessoryGraph.build()
    expected = AccessoryGraph.topology_hash(topology)
    assert expected != before
    assert Bridge.status().topology_hash == expected
    color_ids = control_ids()
    assert %{"13" => _, "2F" => _} = color_ids
    assert Map.take(color_ids, Map.keys(original_ids)) == original_ids

    running = :sys.get_state(Bridge).hap_pid
    with_other_lamp = inventory(bridge, ["1", "2"], ["1", "2", "3"])

    plan =
      reimport_plan(bridge, with_other_lamp)
      |> ReviewPlan.put_entity_resolution(:lights, "3", "import")

    assert {:ok, _} = review(bridge, with_other_lamp, plan)
    assert Repo.get_by!(Light, bridge_id: bridge.id, source_id: "3")
    assert Bridge.status().topology_hash == expected
    assert :sys.get_state(Bridge).hap_pid == running

    white = inventory(bridge, ["1"], ["1", "2", "3"])
    assert {:ok, _} = review(bridge, white, reimport_plan(bridge, white))
    assert Bridge.status().topology_hash == before
    assert control_ids() == original_ids

    assert {:ok, _} = review(bridge, with_other_lamp, reimport_plan(bridge, with_other_lamp))
    assert Bridge.status().topology_hash == expected
    assert control_ids() == color_ids
  end

  test "a replacement member is brought in hidden, in its Area, without targeting the old member",
       %{bridge: bridge, group: group} do
    one = Repo.get_by!(Light, bridge_id: bridge.id, source_id: "1")
    incoming = inventory(bridge, ["3"], ["1", "2", "3", "4"])
    assert {:ok, _} = review(bridge, incoming, reimport_plan(bridge, incoming))
    three = Repo.get_by!(Light, bridge_id: bridge.id, source_id: "3")
    refute three.enabled
    assert three.area_id == one.area_id and not is_nil(three.area_id)
    refute Repo.get_by(Light, bridge_id: bridge.id, source_id: "4")
    assert Groups.member_light_ids(group.id) == [three.id]

    for light <- [one, three] do
      Hueworks.Control.DesiredState.put(:light, light.id, %{power: :on})
      State.put(:light, light.id, %{power: :on})
    end

    assert {:ok, _} = Hueworks.Api.control_entity(:group, group.id, %{"power" => "off"})
    assert %{power: :off} = Hueworks.Control.DesiredState.get(:light, three.id)
    assert %{power: :on} = Hueworks.Control.DesiredState.get(:light, one.id)
  end

  test "an unresolved group is unavailable until repaired, without losing its settings",
       %{bridge: bridge, group: group} do
    group |> Ecto.Changeset.change(display_name: "My study") |> Repo.update!()
    broken = inventory(bridge, ["1", "99"])
    assert {:ok, _} = review(bridge, broken, reimport_plan(bridge, broken))
    assert Groups.member_light_ids(group.id) == []
    assert {:error, _} = Hueworks.Api.control_entity(:group, group.id, %{"power" => "off"})
    repaired = inventory(bridge, ["2"])
    assert {:ok, _} = review(bridge, repaired, reimport_plan(bridge, repaired))
    assert Repo.get!(Group, group.id).display_name == "My study"

    assert Groups.member_light_ids(group.id) == [
             Repo.get_by!(Light, bridge_id: bridge.id, source_id: "2").id
           ]
  end

  defp control_ids do
    {:ok, server, _} = AccessoryGraph.build()
    tree = server |> HAP.AccessoryServer.compile() |> HAP.AccessoryServer.accessories_tree(false)

    for accessory <- tree.accessories,
        service <- accessory.services,
        service.type == "43",
        characteristic <- service.characteristics,
        into: %{} do
      {characteristic.type, {accessory.aid, characteristic.iid}}
    end
  end

  test "HH-IMPORT-2: removing a missing lamp cannot unpublish it while the review transaction is still open",
       %{bridge: bridge} do
    lamp = Repo.get_by!(Light, bridge_id: bridge.id, source_id: "2")
    lamp |> Ecto.Changeset.change(ha_export_mode: :light) |> Repo.update!()
    incoming = inventory(bridge, ["1"], ["1"])

    plan =
      reimport_plan(bridge, incoming) |> ReviewPlan.put_entity_resolution(:lights, "2", "delete")

    # Capture normal MQTT casts and SQL boundaries in the same mailbox, in send order.
    Process.register(self(), Hueworks.HomeAssistant.Export)
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        Repo.config()[:telemetry_prefix] ++ [:query],
        &__MODULE__.record_review_write/4,
        {self(), ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)

    parent = self()

    reader =
      Task.async(fn ->
        Phoenix.PubSub.subscribe(Hueworks.PubSub, Hueworks.DomainEvents.topic())
        send(parent, {:listening, ref})
        assert_receive {:bridge_import_applied, bridge_id}, 2_000
        assert bridge_id == bridge.id
        refute Repo.get(Light, lamp.id)

        Repo.one!(
          from(b in BridgeImport,
            where: b.bridge_id == ^bridge_id and b.status == :applied,
            select: max(b.id)
          )
        )
      end)

    assert_receive {:listening, ^ref}, 2_000
    assert {:ok, %{bridge_import: applied}} = review(bridge, incoming, plan)
    assert Task.await(reader) == applied.id
    id = lamp.id
    {:messages, messages} = Process.info(self(), :messages)
    writes = Enum.filter(messages, &(&1 == {:review_write, ref}))
    assert length(writes) == 2

    assert Enum.filter(
             messages,
             &(&1 in [{:review_write, ref}, {:"$gen_cast", {:remove_light, id}}])
           ) ==
             writes ++ [{:"$gen_cast", {:remove_light, id}}]
  end

  test "a rolled back removal has no export effects", %{bridge: bridge} do
    lamp = Repo.get_by!(Light, bridge_id: bridge.id, source_id: "2")
    lamp |> Ecto.Changeset.change(ha_export_mode: :light) |> Repo.update!()
    incoming = inventory(bridge, ["1"], ["1"])

    plan =
      reimport_plan(bridge, incoming) |> ReviewPlan.put_entity_resolution(:lights, "2", "delete")

    Process.register(self(), Hueworks.HomeAssistant.Export)
    Phoenix.PubSub.subscribe(Hueworks.PubSub, Hueworks.DomainEvents.topic())

    assert {:error, :cancelled} =
             Hueworks.Import.Materialize.commit(bridge.id, fn ->
               Hueworks.Import.Materialize.write!(bridge, incoming, plan)
               refute Repo.get(Light, lamp.id)
               Repo.rollback(:cancelled)
             end)

    assert Repo.get!(Light, lamp.id)
    refute_received {:"$gen_cast", _}
    refute_received {:bridge_import_applied, _}
  end

  def record_review_write(_, _, %{source: "bridge_imports", query: "UPDATE" <> _}, {pid, ref})
      when pid == self(),
      do: send(pid, {:review_write, ref})

  def record_review_write(_, _, _, _), do: :ok

  test "a mixed HA group controls the native light and the template, not the unplaced link", %{
    bridge: hue
  } do
    {ha, group, hidden} = mixed_group(hue)
    native = Repo.get!(Light, hidden.canonical_light_id)
    template = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.template")
    assert {:ok, _} = Groups.update_settings(group, %{area_id: native.area_id})
    expected = Enum.sort([native.id, template.id])

    assert Enum.sort(Hueworks.Picos.Targets.expand_area_targets(native.area_id, [group.id], [])) ==
             expected

    assert Enum.sort(Groups.member_light_ids(group.id)) == expected
    assert {:ok, _} = Hueworks.Api.control_entity(:group, group.id, %{"power" => "on"})
    for id <- expected, do: assert(%{power: :on} = Hueworks.Control.DesiredState.get(:light, id))
    refute Hueworks.Control.DesiredState.get(:light, hidden.id)
  end

  test "stale color controls cannot wake a white-only group", %{group: group} do
    for action <- [{:color, 120, 100}, {:color_temp, 3000}] do
      assert {:error, message} =
               HueworksWeb.LightsLive.Actions.dispatch("group", group.id, action)

      assert message =~ "unsupported_capability"
    end
  end

  test "HH-IMPORT-3: moving a mixed HA group does not rescue a hidden duplicate from native cleanup",
       %{bridge: hue} do
    {ha, group, hidden} = mixed_group(hue)
    assert hidden.id in Enum.map(Repo.preload(group, :lights).lights, & &1.id)

    area = Repo.insert!(%Area{name: "Lounge"})
    assert {:ok, _} = Groups.update_settings(group, %{area_id: area.id})
    assert Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.template").area_id == area.id
    moved = Repo.get!(Light, hidden.id)
    assert {:ok, _} = Bridges.delete_entities(hue)
    assert {moved.area_id, Repo.get(Light, hidden.id) != nil} == {nil, false}
    assert Groups.member_light_ids(group.id) == []
  end

  test "keeping a conflicting HA group separate preserves settings but not the old targets", %{
    bridge: hue
  } do
    {ha, group, hidden} = mixed_group(hue)

    incoming =
      Repo.get_by!(BridgeImport, bridge_id: ha.id).normalized_blob
      |> put_in(["groups", Access.at(0), "metadata", "unique_id"], "replacement")
      |> put_in(["groups", Access.at(0), "metadata", "members"], ["light.template"])
      |> update_in(["memberships", "group_lights"], fn rows ->
        Enum.reject(rows, &(&1["light_source_id"] == "light.wrapper"))
      end)

    plan = reimport_plan(ha, incoming)
    assert plan.groups["light.pair"]["resolution"] == "keep_separate"
    assert {:ok, _} = review(ha, incoming, plan)
    assert Repo.reload!(group).external_id == group.external_id
    assert {:error, _} = Hueworks.Api.control_entity(:group, group.id, %{"power" => "on"})
    refute DesiredState.get(:light, hidden.canonical_light_id)
    assert Groups.member_light_ids(group.id) == []
    refute Map.has_key?(Indexes.observation_indexes(ha.id, :ha).groups, group.source_id)

    accepted =
      reimport_plan(ha, incoming)
      |> ReviewPlan.put_entity_resolution(:groups, "light.pair", "same_entity")

    assert {:ok, _} = review(ha, incoming, accepted)
    template = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.template")
    assert Groups.member_light_ids(group.id) == [template.id]
    assert Map.has_key?(Indexes.observation_indexes(ha.id, :ha).groups, group.source_id)
  end

  test "mixed HA groups use canonical readings and follow later native changes", %{bridge: hue} do
    {ha, group, hidden} = mixed_group(hue)
    template = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.template")
    native = hidden.canonical_light_id
    State.put(:light, native, %{power: :on, brightness: 20, kelvin: 2700})
    State.put(:light, template.id, %{power: :on, brightness: 80, kelvin: 5000})
    indexes = Indexes.observation_indexes(ha.id, :ha)
    GroupState.refresh_group(indexes, group.source_id, report: %{power: :on})
    assert State.get(:group, group.id) == %{power: :on, brightness: 50}
    refute State.get(:light, hidden.id)

    native_indexes = Indexes.observation_indexes(hue.id, :hue)
    State.put(:light, native, %{brightness: 40, kelvin: 5000})
    GroupState.refresh_memberships(native_indexes, native)
    assert State.get(:group, group.id) == %{power: :on, brightness: 60, kelvin: 5000}
    assert State.group_report(group.id) == %{power: :on}
  end

  test "an HA group snapshot fills gaps from already observed native members", %{bridge: hue} do
    {ha, group, hidden} = mixed_group(hue)
    State.put(:light, hidden.canonical_light_id, %{power: :on, brightness: 42})

    # The native light isn't a local HA observation. The template is unavailable.
    get = fn _, _, _ ->
      body =
        Jason.encode!([
          %{entity_id: "light.template", state: "unavailable", attributes: %{}},
          %{entity_id: group.source_id, state: "off", attributes: %{}}
        ])

      {:ok, %HTTPoison.Response{status_code: 200, body: body}}
    end

    assert :ok = Hueworks.Control.Bootstrap.HomeAssistant.run(ha, http_get: get)
    assert State.group_report(group.id) == %{power: :off}
    assert State.get(:group, group.id) == %{power: :off, brightness: 42}

    assert {:ok, %{physical_state: %{"power" => "off", "brightness" => 42}}} =
             Hueworks.Api.group(group.id)

    assert %{power: :off, brightness: 42} =
             DisplayState.build_group_state([group])[group.id]

    assert {:ok, 42} =
             ValueStore.get_value(
               kind: :group,
               id: group.id,
               characteristic: :brightness
             )

    assert %{"state" => "OFF", "brightness" => 42} =
             Messages.light_state_payload(:group, group)
  end

  test "an open Hue stream picks up HA links on import and lets go on removal", %{bridge: hue} do
    alias Hueworks.Subscription.HueEventStream.Connection
    ref = make_ref()

    stream =
      Indexes.observation_indexes(hue.id, :hue)
      |> Map.merge(%{
        bridge: hue,
        ref: ref,
        async_response: %HTTPoison.AsyncResponse{id: ref},
        buffer: "",
        last_refresh_at: System.monotonic_time(:millisecond)
      })

    emit = fn stream, brightness ->
      event = %{
        type: "light",
        id_v1: "/lights/1",
        on: %{on: true},
        dimming: %{brightness: brightness}
      }

      chunk = "data: " <> Jason.encode!(event) <> "\n\n"

      {:noreply, stream} =
        Connection.handle_info(%HTTPoison.AsyncChunk{id: ref, chunk: chunk}, stream)

      stream
    end

    {ha, group, _} = mixed_group(hue)
    stream = emit.(stream, 42)
    assert State.get(:group, group.id) == %{power: :on, brightness: 42}
    refute State.group_report(group.id)
    version = State.observation_version(:group, group.id)
    assert {:ok, _} = Bridges.delete_entities(ha)
    emit.(stream, 64)
    assert State.observation_version(:group, group.id) == version
  end

  test "unlinking an HA member invalidates the former native stream as well", %{bridge: hue} do
    {ha, group, hidden} = mixed_group(hue)
    alias Hueworks.Lights
    old = Indexes.observation_indexes(hue.id, :hue)
    assert {:ok, _} = Lights.update_link(hidden, nil)
    assert Indexes.stale?(old, hue.id)
    refreshed = Indexes.observation_indexes(hue.id, :hue)
    State.put(:light, hidden.canonical_light_id, %{power: :on})
    GroupState.refresh_memberships(refreshed, hidden.canonical_light_id)
    refute State.get(:group, group.id)
    assert hidden.id in Indexes.observation_indexes(ha.id, :ha).group_members[group.source_id]
  end

  test "losing a native member retires the projection on the group's other native bridge", %{
    bridge: hue
  } do
    {ha, group, _hidden} = mixed_group(hue)

    other =
      insert_bridge!(%{
        type: :hue,
        name: "Other",
        host: "other.invalid",
        credentials: %{"api_key" => "other"}
      })

    lamp =
      Repo.insert!(%Light{bridge_id: other.id, source: :hue, source_id: "1", name: "Other lamp"})

    template = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.template")
    assert {:ok, _} = Hueworks.Lights.update_link(template, lamp.id)
    stream = Indexes.observation_indexes(other.id, :hue)
    State.put(:light, lamp.id, %{power: :on})
    GroupState.refresh_memberships(stream, lamp.id)
    assert State.get(:group, group.id) == %{power: :on}
    assert {:ok, _} = Bridges.delete_entities(hue)
    assert Indexes.version(other.id) != stream.index_version
    assert Groups.member_light_ids(group.id) == []
  end

  test "a separate bridge import does not discard an in-flight Hue snapshot", %{bridge: hue} do
    lamp = Repo.get_by!(Light, bridge_id: hue.id, source_id: "1")

    get = fn url, _, _ ->
      if String.ends_with?(url, "/lights") do
        ha =
          insert_bridge!(%{
            type: :ha,
            name: "HA",
            host: "ha.invalid",
            credentials: %{"token" => "test"}
          })

        incoming = floor_inventory(ha, ["kitchen"])
        assert {:ok, _} = review(ha, incoming, Plan.build_default(incoming))

        {:ok,
         %HTTPoison.Response{
           status_code: 200,
           body: Jason.encode!(%{"1" => %{state: %{on: true}}})
         }}
      else
        {:ok, %HTTPoison.Response{status_code: 200, body: "{}"}}
      end
    end

    assert :ok = Hueworks.Control.Bootstrap.Hue.run(hue, http_get: get)
    assert State.get(:light, lamp.id) == %{power: :on}
  end

  test "a native snapshot can fill a linked group's gaps without replacing a direct report", %{
    bridge: hue
  } do
    {_, group, _} = mixed_group(hue)
    State.put(:group, group.id, %{power: :off})

    get = fn url, _, _ ->
      body =
        if String.ends_with?(url, "/lights"),
          do: %{"1" => %{state: %{on: true, bri: 127}}},
          else: %{}

      {:ok, %HTTPoison.Response{status_code: 200, body: Jason.encode!(body)}}
    end

    assert :ok = Hueworks.Control.Bootstrap.Hue.run(hue, http_get: get)
    assert State.get(:group, group.id) == %{power: :off, brightness: 50}
    assert State.group_report(group.id) == %{power: :off}
  end

  test "a Caseta zone used through a linked HA group reports even with individual controls hidden" do
    alias Hueworks.Subscription.CasetaEventStream.Connection

    bridge =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta",
        host: "caseta.invalid",
        credentials: %{"cert_path" => "cert", "key_path" => "key", "cacert_path" => "ca"}
      })

    ha =
      insert_bridge!(%{
        type: :ha,
        name: "HA",
        host: "ha.invalid",
        credentials: %{"token" => "test"}
      })

    zone =
      Repo.insert!(%Light{
        bridge_id: bridge.id,
        source: :caseta,
        source_id: "42",
        name: "Dimmer",
        enabled: false
      })

    link =
      Repo.insert!(%Light{
        bridge_id: ha.id,
        source: :ha,
        source_id: "light.zone",
        name: "Zone",
        enabled: false,
        canonical_light_id: zone.id
      })

    group =
      Repo.insert!(%Group{
        bridge_id: ha.id,
        source: :ha,
        source_id: "light.group",
        name: "Group",
        metadata: %{"members" => [link.source_id]}
      })

    Repo.insert!(%Hueworks.Schemas.GroupLight{group_id: group.id, light_id: link.id})
    {:reply, :ok, state} = Connection.handle_call(:refresh_indexes, self(), %{bridge: bridge})
    payload = %{Body: %{ZoneStatus: %{Zone: %{href: "/zone/42"}, Level: 70}}}
    assert {:noreply, _} = Connection.handle_frame(Jason.encode!(payload), state)
    assert State.get(:light, zone.id) == %{power: :on, brightness: 70}
    assert State.get(:group, group.id) == %{power: :on, brightness: 70}
    refute State.get(:light, link.id)
  end

  test "a newly required light inherits its HA Floor and is offered for scene assignment" do
    ha =
      insert_bridge!(%{
        type: :ha,
        name: "HA",
        host: "ha.invalid",
        credentials: %{"token" => "test"}
      })

    main = Repo.insert!(%Area{name: "Main Floor"})

    {:ok, [floor]} =
      Hueworks.ExternalSpaces.sync_bridge_spaces(ha, [
        %{kind: "ha_floor", external_id: "main", name: "Main"}
      ])

    {:ok, _} = Hueworks.ExternalSpaces.put_mapping(floor, main)
    first = floor_inventory(ha, ["kitchen"])
    initial = Plan.build_default(first) |> ReviewPlan.put_area("kitchen", %{"action" => "skip"})
    assert {:ok, %{bridge: ha}} = review(ha, first, initial)
    assert Repo.get_by!(Light, source_id: "light.kitchen").area_id == main.id

    next = floor_inventory(ha, ["kitchen", "pantry"])
    original = reimport_plan(ha, next)

    # An incidental name match must not turn an inherited choice into a direct mapping.
    Repo.insert!(%Area{name: "Pantry"})
    plan = reimport_plan(ha, next)

    assert Enum.map([original, plan], &ReviewPlan.entity_target_area(&1, :lights, "light.pantry")) ==
             [to_string(main.id), to_string(main.id)]

    {:ok, _} = Hueworks.Scenes.create_scene(%{name: "Evening", area_id: main.id})
    assert {:ok, _} = review(ha, next, plan)
    refute Map.has_key?(Hueworks.ExternalSpaces.mapping_ids_for_bridge(ha), {"ha_area", "pantry"})
    pantry = Repo.get_by!(Light, source_id: "light.pantry")
    group = Repo.get_by!(Group, source_id: "light.all")
    refute pantry.enabled
    assert pantry.area_id == main.id
    assert {:ok, _} = Hueworks.Api.control_entity(:group, group.id, %{"power" => "on"})
    assert DesiredState.get(:light, pantry.id).power == :on
    assert Enum.any?(Hueworks.Scenes.Coverage.review(main.id).lights, &(&1.id == pantry.id))
  end

  defp floor_inventory(ha, ids) do
    HomeAssistant.normalize(ha, %{
      floors: [%{floor_id: "main", name: "Main"}],
      areas: Enum.map(ids, &%{area_id: &1, name: String.capitalize(&1), floor_id: "main"}),
      light_entities:
        Enum.map(
          ids,
          &%{entity_id: "light." <> &1, unique_id: &1, platform: "template", area_id: &1}
        ),
      group_entities: [
        %{entity_id: "light.all", unique_id: "pair", members: Enum.map(ids, &("light." <> &1))}
      ]
    })
  end

  defp mixed_group(hue) do
    ha =
      insert_bridge!(%{
        type: :ha,
        name: "Assistant",
        host: "ha.invalid",
        credentials: %{"token" => "test"}
      })

    members = ["light.wrapper", "light.template"]

    incoming =
      HomeAssistant.normalize(ha, %{
        light_entities: [
          %{
            entity_id: "light.wrapper",
            unique_id: "ha-1",
            platform: "hue",
            supported_color_modes: ["brightness"],
            device: %{connections: [["mac", "aa:bb:cc:00:00:01"]]}
          },
          %{
            entity_id: "light.template",
            unique_id: "ha-2",
            platform: "template",
            supported_color_modes: ["brightness"]
          }
        ],
        group_entities: [%{entity_id: "light.pair", unique_id: "pair", members: members}]
      })

    assert {:ok, _} = review(ha, incoming, Plan.build_default(incoming))
    group = Repo.get_by!(Group, bridge_id: ha.id, source_id: "light.pair")
    hidden = Repo.get_by!(Light, bridge_id: ha.id, source_id: "light.wrapper")
    assert hidden.canonical_light_id == Repo.get_by!(Light, bridge_id: hue.id, source_id: "1").id
    assert is_nil(hidden.area_id) and not hidden.enabled
    assert is_nil(group.canonical_group_id)
    {ha, group, hidden}
  end

  defp reimport_plan(bridge, incoming) do
    ReimportPlan.build(incoming, NormalizeFromDb.normalize(bridge), Repo.all(Area)).plan
  end

  defp review(bridge, incoming, plan) do
    row =
      Repo.insert!(%BridgeImport{
        bridge_id: bridge.id,
        raw_blob: %{},
        normalized_blob: incoming,
        status: :normalized,
        imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    Import.apply_review(bridge, row, incoming, plan)
  end

  defp inventory(bridge, members, ids \\ ["1", "2"]) do
    lights =
      Map.new(ids, fn id ->
        {id,
         %{
           "name" => "Lamp " <> id,
           "uniqueid" => "bulb-" <> id,
           "mac" => "aa:bb:cc:00:00:0" <> id,
           "capabilities" => %{"brightness" => true, "color" => id == "2"}
         }}
      end)

    Hue.normalize(bridge, %{
      "lights" => lights,
      "groups" => %{"7" => %{"type" => "Room", "name" => "Study", "lights" => members}}
    })
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defmodule PairedTransport do
    def paired?(_), do: true
    def start_link(_), do: Supervisor.start_link([], strategy: :one_for_one)
  end
end
