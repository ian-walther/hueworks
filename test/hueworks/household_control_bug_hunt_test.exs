defmodule Hueworks.HouseholdControlBugHuntTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.{ActiveScenes, Api, Scenes}
  alias Hueworks.Control.{Bootstrap, CircadianPoller, DesiredState, LightStateSemantics, State}
  alias Hueworks.Control.{DispatchReceipt, Executor, Planner}
  alias Hueworks.HomeAssistant.Export.{Commands, Messages}
  alias Hueworks.HomeKit.AccessoryGraph
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}

  setup do
    area = Repo.insert!(%Area{name: "Study"})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hub",
        host: "hue.invalid",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        source: :hue,
        source_id: "1",
        bridge_id: bridge.id,
        name: "Lamp",
        area_id: area.id,
        supports_temp: true
      })

    %{area: area, light: light}
  end

  test "HH-API-1: a brightness request to a power-only plug cannot turn it on", %{light: lamp} do
    plug =
      Repo.insert!(%Light{
        source: :hue,
        source_id: "2",
        bridge_id: lamp.bridge_id,
        name: "Plug",
        area_id: lamp.area_id,
        supports_brightness: false
      })

    assert {:ok, _} = Api.control_entity(:light, lamp.id, %{"brightness" => 35})
    assert %{brightness: 35} = DesiredState.get(:light, lamp.id)
    DesiredState.put(:light, plug.id, %{power: :off})

    result = Api.control_entity(:light, plug.id, %{"brightness" => 35})

    actual =
      DesiredState.get(:light, plug.id) |> LightStateSemantics.effective_desired_for_light(plug)

    assert {result, actual} == {{:error, :unsupported_capability}, %{power: :off}}
  end

  test "HH-API-1: exporting an on/off-only lamp as a light does not advertise a dimmer", %{
    light: lamp
  } do
    plug =
      lamp
      |> Ecto.Changeset.change(
        supports_brightness: false,
        supports_temp: false,
        ha_export_mode: :light,
        homekit_export_mode: :light
      )
      |> Repo.update!()

    {:ok, server, _} = AccessoryGraph.build()
    tree = server |> HAP.AccessoryServer.compile() |> HAP.AccessoryServer.accessories_tree()

    types =
      for accessory <- tree.accessories,
          service <- accessory.services,
          characteristic <- service.characteristics,
          do: characteristic.type

    assert "25" in types
    assert {:ok, %{capabilities: %{supports_brightness: false}}} = Api.light(plug.id)

    assert {:error, code} =
             Hueworks.HomeKit.ValueStore.put_value(35,
               kind: :light,
               id: plug.id,
               characteristic: :brightness
             )

    assert code == Hueworks.HomeKit.Status.read_only()
    assert {:ok, {:power, :on}} = Commands.normalize_light_command(%{"state" => "ON"}, plug)

    assert {Messages.State.supported_color_modes(plug), "8" in types,
            Commands.normalize_light_command(%{"brightness" => 35}, plug)} ==
             {["onoff"], false, :error}
  end

  test "HH-API-2: a second writable group with no display Area prevents an unsafe exact name match",
       ctx do
    other = Repo.insert!(%Area{name: "Landing"})

    strip =
      Repo.insert!(%Light{
        source: :hue,
        source_id: "2",
        bridge_id: ctx.light.bridge_id,
        name: "Strip",
        area_id: other.id
      })

    first = pair_group("1", ctx.area.id, ctx.light)
    second = pair_group("2", nil, strip)
    results = Api.search_entities("Lamps")
    assert results.exact_match_count == 2

    for {group, lamp} <- [{first, ctx.light}, {second, strip}] do
      assert {:ok, _} = Api.control_entity(:group, group.id, %{"power" => "on"})
      assert %{power: :on} = DesiredState.get(:light, lamp.id)
    end

    assert results.exact_controllable_match_count == 2
  end

  test "HH-API-2: naming an Area on a group does not make unplaced members writable", ctx do
    lamp = ctx.light |> Ecto.Changeset.change(area_id: nil) |> Repo.update!()
    group = pair_group("1", ctx.area.id, lamp)
    assert {:error, :not_found} = Api.control_entity(:group, group.id, %{"power" => "on"})
    assert Api.search_entities("Lamps").exact_controllable_match_count == 0
  end

  test "HH-API-2: only usable groups with placed members count, even past the search limit",
       ctx do
    disabled = ctx.light |> Ecto.Changeset.change(enabled: false) |> Repo.update!()

    unplaced =
      Repo.insert!(%Light{
        name: "New",
        source: :hue,
        bridge_id: disabled.bridge_id,
        source_id: "2"
      })

    mixed = pair_group("1", nil, disabled)
    Repo.insert!(%GroupLight{group_id: mixed.id, light_id: unplaced.id})
    empty = pair_group("2", nil, disabled)
    Repo.delete_all(from(gl in GroupLight, where: gl.group_id == ^empty.id))

    pair_group("3", ctx.area.id, disabled)
    |> Ecto.Changeset.change(enabled: false)
    |> Repo.update!()

    pair_group("4", ctx.area.id, disabled)
    |> Ecto.Changeset.change(canonical_group_id: mixed.id)
    |> Repo.update!()

    pair_group("5", ctx.area.id, disabled)

    results = Api.search_entities("Lamps", limit: 1)
    assert length(results.results) == 1
    assert {results.exact_match_count, results.exact_controllable_match_count} == {5, 2}
    assert {:error, :no_members} = Api.control_entity(:group, empty.id, %{"power" => "on"})
    assert {:ok, _} = Api.control_entity(:group, mixed.id, %{"power" => "on"})
    assert DesiredState.get(:light, disabled.id).power == :on
    assert DesiredState.get(:light, unplaced.id) == nil
  end

  defp pair_group(source_id, area_id, lamp) do
    group =
      Repo.insert!(%Group{
        source: :hue,
        source_id: source_id,
        bridge_id: lamp.bridge_id,
        name: "Lamps",
        area_id: area_id
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: lamp.id})
    group
  end

  test "HH-EXEC-1: a short pause between slider writes does not give Hue a new rate budget", %{
    light: lamp
  } do
    parent = self()
    clock = start_supervised!({Agent, fn -> 1000 end})
    now = fn :millisecond -> Agent.get(clock, & &1) end

    dispatch = fn action ->
      send(parent, {:sent, action.desired.brightness, now.(:millisecond)})
      :ok
    end

    server =
      start_supervised!(
        {Executor,
         name: nil, now_fn: now, dispatch_fun: dispatch, bridge_rate_fun: fn _ -> 10 end}
      )

    for {key, value} <- [control_executor_enabled: true, control_executor_server: server] do
      previous = Application.get_env(:hueworks, key)
      Application.put_env(:hueworks, key, value)
      on_exit(fn -> restore_app_env(:hueworks, key, previous) end)
    end

    assert {:ok, _} = Api.control_entity(:light, lamp.id, %{"brightness" => 25})
    Executor.tick(server)
    assert_received {:sent, 25, 1000}
    assert Executor.stats(server).queues[lamp.bridge_id] in [nil, 0]

    Agent.update(clock, fn _ -> 1040 end)
    assert {:ok, _} = Api.control_entity(:light, lamp.id, %{"brightness" => 45})
    Executor.tick(server)
    refute_received {:sent, 45, 1040}

    Agent.update(clock, fn _ -> 1100 end)
    Executor.tick(server)
    assert_received {:sent, 45, 1100}
  end

  test "HH-HUE-1: a white scene must replace active Hue color even when the last ct matches",
       ctx do
    lamp = ctx.light |> Ecto.Changeset.change(supports_color: true) |> Repo.update!()
    bridge = Repo.get!(Hueworks.Schemas.Bridge, lamp.bridge_id)
    target = scene(ctx, "Read", 50)

    # Red needs a white command regardless of the inactive temperature field.
    counts =
      for {mode, ct} <- [{"ct", 333}, {"xy", 222}, {"xy", 333}] do
        get = fn url, [], _ ->
          xy = if mode == "ct", do: [0.437, 0.404], else: [0.68, 0.31]
          light = %{state: %{on: true, bri: 127, ct: ct, colormode: mode, xy: xy}}
          result = if String.ends_with?(url, "/lights"), do: %{"1" => light}, else: %{}
          {:ok, %HTTPoison.Response{status_code: 200, body: Jason.encode!(result)}}
        end

        assert :ok = Bootstrap.Hue.run(bridge, http_get: get)
        assert Map.has_key?(State.get(:light, lamp.id), :x) == (mode == "xy")
        assert {:ok, receipt} = Api.activate_scene(target.id)
        assert %{power: :on, brightness: 50, kelvin: 3000} = DesiredState.get(:light, lamp.id)
        receipt.plan.action_count
      end

    assert counts == [0, 1, 1]
  end

  test "a queued first attempt cannot affect a return to the observed scene", ctx do
    server = use_executor(now_fn: fn _ -> 1000 end)
    light = ctx.light
    bright = scene(ctx, "Bright", 90)
    State.put(:light, light.id, %{power: :on, brightness: 90, kelvin: 3000})
    dim = DesiredState.put(:light, light.id, %{power: :on, brightness: 25, kelvin: 3000})

    [action] = Planner.plan_area(ctx.area.id, %{{:light, light.id} => dim})
    assert :ok = Executor.enqueue([Map.put(action, :not_before, 61_000)], server: server)

    assert Executor.stats(server).queues[light.bridge_id] == 1
    assert {:ok, %{plan: %{action_count: 0}}} = Api.activate_scene(bright.id)
  end

  for phase <- [:in_flight, :settling, :awaiting_retry] do
    test "switching back to the last observed scene supersedes a dim command while #{phase}",
         ctx do
      owner = self()

      dispatch = fn action ->
        send(owner, {:sent, self(), action.desired})

        receive do
          :ack -> :ok
          :reply_lost -> {:error, {:http_error, :closed}}
        end
      end

      server =
        use_executor(dispatch_fun: dispatch, settlement_floor_ms: 60_000, backoff_ms: 60_000)

      bright = scene(ctx, "Bright", 90)
      dim = scene(ctx, "Dim", 25)
      State.put(:light, ctx.light.id, %{power: :on, brightness: 90, kelvin: 3000})
      assert {:ok, %{plan: %{action_count: 0}}} = Api.activate_scene(bright.id)
      assert {:ok, _} = Api.activate_scene(dim.id)
      assert_receive {:sent, worker, %{brightness: 25}}, 1_000

      case unquote(phase) do
        :in_flight ->
          :ok

        :settling ->
          send(worker, :ack)
          assert Executor.stats(server).settlements == 1

        :awaiting_retry ->
          send(worker, :reply_lost)
          assert Executor.stats(server).queues[ctx.light.bridge_id] == 1
      end

      # No new event yet. This 90% reading predates the pending 25% command.
      assert {:ok, receipt} = Api.activate_scene(bright.id)
      if unquote(phase) == :in_flight, do: send(worker, :ack)
      assert receipt.plan.action_count == 1
      assert_receive {:sent, replacement, %{brightness: 90}}, 1_000
      send(replacement, :ack)
    end
  end

  test "presence reversing mid-fade cannot interrupt the other member of a scene group",
       %{area: area, light: desk} do
    owner = self()

    server =
      use_executor(
        dispatch_fun: fn action ->
          send(owner, {:sent, action})
          {:ok, DispatchReceipt.new(action.apply_opts.transition_ms)}
        end
      )

    other =
      Repo.insert!(%Light{
        source: :hue,
        source_id: "2",
        bridge_id: desk.bridge_id,
        name: "Corner",
        area_id: area.id,
        supports_temp: true
      })

    group = pair_group("3", area.id, desk)
    Repo.insert!(%GroupLight{group_id: group.id, light_id: other.id})

    input =
      Repo.insert!(%Hueworks.Schemas.PresenceInput{
        area_id: area.id,
        name: "Desk",
        occupied: true
      })

    {:ok, target} =
      Scenes.create_manual_light_state("Low", %{"brightness" => "40", "temperature" => "3000"})

    {:ok, scene} = Scenes.create_scene(%{name: "Work", area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "Office",
          light_ids: [desk.id, other.id],
          light_state_id: to_string(target.id),
          light_defaults: %{desk.id => :follow_presence},
          light_presence_inputs: %{desk.id => input.id}
        }
      ])

    assert {:ok, _, _} = Scenes.activate_scene(scene.id, transition_ms: 60_000)
    assert_receive {:sent, %{type: :group, apply_opts: %{transition_ms: 60_000}}}, 1_000
    assert Executor.stats(server).settlements == 2
    before = :sys.get_state(server).settlements[{:light, other.id}]
    State.put(:light, desk.id, %{power: :on, brightness: 40, kelvin: 3000})

    desk_id = desk.id

    for {occupied, power} <- [{false, :off}, {true, :on}] do
      assert {:ok, _} =
               Hueworks.PresenceInputs.set_occupied(input.id, occupied,
                 refresh_home_assistant: false
               )

      assert_receive {:sent,
                      %{
                        type: :light,
                        id: ^desk_id,
                        desired: %{power: ^power},
                        operation: %{origin: :presence}
                      }},
                     1_000

      assert Executor.stats(server).settlements == 2
      assert :sys.get_state(server).settlements[{:light, other.id}] == before
    end

    refute_received {:sent, _}
  end

  defp use_executor(opts) do
    server = start_supervised!({Executor, [name: nil] ++ opts})

    for {key, value} <- [control_executor_enabled: true, control_executor_server: server] do
      previous = Application.get_env(:hueworks, key)
      Application.put_env(:hueworks, key, value)
      on_exit(fn -> restore_app_env(:hueworks, key, previous) end)
    end

    server
  end

  test "HH-SCENE-1: a tick that already read the active scene cannot overwrite a newer activation",
       ctx do
    day = scene(ctx, "Day", 90)
    evening = scene(ctx, "Evening", 25)

    {:ok, _, _} =
      Scenes.activate_scene(day.id, now: DateTime.add(DateTime.utc_now(), -5, :minute))

    assert %{brightness: 90} = DesiredState.get(:light, ctx.light.id)

    during_paused_tick(fn ->
      {:ok, _, _} = Scenes.activate_scene(evening.id)
      assert %{brightness: 25} = DesiredState.get(:light, ctx.light.id)
    end)

    assert ActiveScenes.get_for_area(ctx.area.id).scene_id == evening.id
    assert %{brightness: 25} = DesiredState.get(:light, ctx.light.id)
  end

  test "HH-SCENE-1: a manual power override and a subsequent reactivation each supersede a tick",
       ctx do
    day = scene(ctx, "Day", 90)

    {:ok, _, _} =
      Scenes.activate_scene(day.id, now: DateTime.add(DateTime.utc_now(), -5, :minute))

    during_paused_tick(fn ->
      assert {:ok, _} = Api.control_entity(:light, ctx.light.id, %{"power" => "off"})
    end)

    assert %{power: :off} = DesiredState.get(:light, ctx.light.id)

    assert ActiveScenes.power_overrides(ActiveScenes.get_for_area(ctx.area.id)) == %{
             ctx.light.id => :off
           }

    during_paused_tick(fn ->
      assert {:ok, _, _} = Scenes.activate_scene(day.id, transition_ms: 60_000)
    end)

    active = ActiveScenes.get_for_area(ctx.area.id)
    assert ActiveScenes.circadian_deferred?(active, DateTime.utc_now())
    assert ActiveScenes.power_overrides(active) == %{}
    assert %{power: :on, brightness: 90} = DesiredState.get(:light, ctx.light.id)
  end

  test "HH-SCENE-1: a tick cannot undo a manual dim after clearing the scene", ctx do
    day = scene(ctx, "Day", 90)

    {:ok, _, _} =
      Scenes.activate_scene(day.id, now: DateTime.add(DateTime.utc_now(), -5, :minute))

    during_paused_tick(fn ->
      assert :ok = ActiveScenes.clear_for_area(ctx.area.id)
      assert {:ok, _} = Api.control_entity(:light, ctx.light.id, %{"brightness" => 32})
    end)

    assert ActiveScenes.get_for_area(ctx.area.id) == nil
    assert %{brightness: 32} = DesiredState.get(:light, ctx.light.id)
  end

  test "HH-SCENE-2: simultaneous manual power changes on different lights both survive a poll",
       ctx do
    second =
      Repo.insert!(%Light{
        source: :hue,
        source_id: "2",
        bridge_id: ctx.light.bridge_id,
        name: "Corner",
        area_id: ctx.area.id
      })

    ids = [ctx.light.id, second.id]

    {:ok, state} =
      Scenes.create_manual_light_state("Low", %{"brightness" => "25", "temperature" => "2700"})

    {:ok, scene} = Scenes.create_scene(%{name: "Night", area_id: ctx.area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{
          name: "Lamps",
          light_ids: ids,
          light_state_id: to_string(state.id),
          light_defaults: Map.new(ids, &{&1, :default_off})
        }
      ])

    {:ok, _, _} =
      Scenes.activate_scene(scene.id, now: DateTime.add(DateTime.utc_now(), -5, :minute))

    for id <- ids, do: assert(DesiredState.get(:light, id).power == :off)

    parent = self()
    ref = make_ref()
    on_exit(fn -> :telemetry.detach(ref) end)

    first =
      Task.async(fn ->
        pause_on_next_active_read(parent, ref)
        Api.control_entity(:light, ctx.light.id, %{"power" => "on"})
      end)

    assert_receive {:active_read, ^ref}, 2000

    other =
      Task.async(fn ->
        send(parent, {:requesting, ref})
        Api.control_entity(:light, second.id, %{"power" => "on"})
      end)

    assert_receive {:requesting, ^ref}
    # A competing command must wait for the first override to commit.
    try do
      assert Task.yield(other, 100) == nil
    after
      send(first.pid, {:resume, ref})
    end

    assert {:ok, _} = Task.await(first)
    assert {:ok, _} = Task.await(other)
    for id <- ids, do: assert(DesiredState.get(:light, id).power == :on)

    assert :ok = CircadianPoller.run_tick()
    assert Enum.map(ids, &DesiredState.get(:light, &1).power) == [:on, :on]
  end

  defp during_paused_tick(fun) do
    parent = self()
    ref = make_ref()
    on_exit(fn -> :telemetry.detach(ref) end)

    tick =
      Task.async(fn ->
        pause_on_next_active_read(parent, ref)
        CircadianPoller.run_tick()
      end)

    assert_receive {:active_read, ^ref}, 2000

    try do
      fun.()
    after
      send(tick.pid, {:resume, ref})
    end

    assert :ok = Task.await(tick)
  end

  defp pause_on_next_active_read(parent, ref) do
    :ok =
      :telemetry.attach(
        ref,
        Repo.config()[:telemetry_prefix] ++ [:query],
        &__MODULE__.after_active_read/4,
        {self(), parent, ref}
      )
  end

  def after_active_read(
        _,
        _,
        %{source: "active_scenes", query: "SELECT" <> _},
        {worker, parent, ref}
      )
      when self() == worker do
    unless Process.put(ref, true) do
      send(parent, {:active_read, ref})

      receive do
        {:resume, ^ref} -> :ok
      after
        5000 -> exit(:audit_timeout)
      end
    end
  end

  def after_active_read(_, _, _, _), do: :ok

  defp scene(ctx, name, level) do
    {:ok, saved} =
      Scenes.create_manual_light_state(name, %{
        "brightness" => to_string(level),
        "temperature" => "3000"
      })

    {:ok, scene} = Scenes.create_scene(%{name: name, area_id: ctx.area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{name: name, light_ids: [ctx.light.id], light_state_id: to_string(saved.id)}
      ])

    scene
  end
end
