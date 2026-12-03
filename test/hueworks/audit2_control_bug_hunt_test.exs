defmodule Hueworks.Audit2ControlBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md, found while
  auditing the second fix run's manual-control changes. Excluded from the default run; use
  `mix test --only bug_hunt`.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.ActiveScenes
  alias Hueworks.Api.Control, as: ApiControl
  alias Hueworks.Control.{DesiredState, Executor, State}
  alias Hueworks.HomeAssistant.Export.Router.EntityCommands
  alias Hueworks.HomeKit.{ValueStore, Writer}
  alias Hueworks.Scenes
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}
  alias HueworksWeb.LightsLive.Actions, as: LightsLiveActions

  setup do
    {:ok, actions} = start_supervised({Agent, fn -> [] end}, id: {:audit2_actions, self()})

    dispatch_fun = fn action ->
      Agent.update(actions, &(&1 ++ [action]))
      :ok
    end

    server = {:global, {:audit2_control_executor, self()}}

    {:ok, _pid} =
      start_supervised(
        {Executor,
         name: server,
         dispatch_fun: dispatch_fun,
         bridge_rate_fun: fn _ -> 1 end,
         settlement_floor_ms: 10}
      )

    original_enabled = Application.get_env(:hueworks, :control_executor_enabled)
    original_server = Application.get_env(:hueworks, :control_executor_server)
    Application.put_env(:hueworks, :control_executor_enabled, true)
    Application.put_env(:hueworks, :control_executor_server, server)

    on_exit(fn ->
      restore_app_env(:hueworks, :control_executor_enabled, original_enabled)
      restore_app_env(:hueworks, :control_executor_server, original_server)
    end)

    bridge =
      insert_bridge!(%{
        name: "Hue Bridge",
        type: :hue,
        host: "192.0.2.10",
        credentials: %{"api_key" => "test"}
      })

    {:ok, bridge: bridge}
  end

  # `Lights.ManualControl` commands each target light under the light's own Area and no
  # longer reads the caller's Area for membership (BH-SCN-2), so the Lights page switches a
  # group that has no Area of its own. The API, the Home Assistant export, and HomeKit still
  # require the group's own `area_id` before they call it: the API answers "not found", the
  # export drops the command without a log line, and HomeKit answers "not controllable".
  # Both exports publish such a group (neither filters on its Area).
  describe "BH-SCN-10: a group with no Area of its own is commanded through its placed members" do
    setup %{bridge: bridge} do
      kitchen = Repo.insert!(%Area{name: "Kitchen"})
      dining = Repo.insert!(%Area{name: "Dining"})
      kitchen_light = insert_light!(bridge, kitchen, "Kitchen Pendant")
      dining_light = insert_light!(bridge, dining, "Dining Pendant")

      zone =
        Repo.insert!(%Group{
          name: "Downstairs Zone",
          display_name: "Downstairs Zone",
          source: :hue,
          source_id: "group-#{System.unique_integer([:positive])}",
          bridge_id: bridge.id,
          area_id: nil,
          enabled: true,
          ha_export_mode: :light,
          homekit_export_mode: :light
        })

      for light <- [kitchen_light, dining_light],
          do: Repo.insert!(%GroupLight{group_id: zone.id, light_id: light.id})

      # Control: the Lights page switches the unplaced group's members on, then off again.
      assert {:ok, _result} = LightsLiveActions.dispatch("group", zone.id, :on)
      assert %{power: :on} = DesiredState.get(:light, kitchen_light.id)
      assert %{power: :on} = DesiredState.get(:light, dining_light.id)
      assert {:ok, _result} = LightsLiveActions.dispatch("group", zone.id, :off)
      assert %{power: :off} = DesiredState.get(:light, kitchen_light.id)

      {:ok, zone: zone, kitchen_light: kitchen_light, dining_light: dining_light}
    end

    test "from the API", ctx do
      result = ApiControl.control_entity(:group, ctx.zone.id, %{"power" => "on"})

      assert match?({:ok, _reply}, result), "the API answered #{inspect(result)}"
      assert %{power: :on} = DesiredState.get(:light, ctx.kitchen_light.id)
      assert %{power: :on} = DesiredState.get(:light, ctx.dining_light.id)
    end

    test "from the Home Assistant export", ctx do
      _ =
        EntityCommands.handle_light_command(
          :group,
          ctx.zone.id,
          ~s({"state":"ON"}),
          %{},
          fn _topic, _payload, _opts -> :ok end
        )

      assert %{power: :on} = DesiredState.get(:light, ctx.kitchen_light.id)
      assert %{power: :on} = DesiredState.get(:light, ctx.dining_light.id)
    end

    test "from HomeKit", ctx do
      result = ValueStore.put_value(true, kind: :group, id: ctx.zone.id, characteristic: :on)

      assert result == :ok, "HomeKit answered #{inspect(result)}"
      :ok = Writer.flush()
      assert %{power: :on} = DesiredState.get(:light, ctx.kitchen_light.id)
      assert %{power: :on} = DesiredState.get(:light, ctx.dining_light.id)
    end
  end

  # Within an Area with an active scene, only the lights the scene covers follow it; a light
  # it does not cover takes the no-scene rules, levels included (`planned_architecture.md`,
  # "Preserve Manual Control Semantics"; `ManualControl` since BH-SCN-1). HomeKit's accept
  # check (`ValueStore.ensure_writable/3`) still refuses a level write for every light in an
  # Area that has an active scene, unless the write wakes a light.
  describe "BH-HK-11: HomeKit accepts a level for a light the active scene does not cover" do
    test "a Brightness write to an on light outside the scene is applied", %{bridge: bridge} do
      area = Repo.insert!(%Area{name: "Study"})
      covered = insert_light!(bridge, area, "Desk Lamp", homekit_export_mode: :light)
      outside = insert_light!(bridge, area, "Shelf Lamp", homekit_export_mode: :light)

      {:ok, light_state} = Scenes.create_manual_light_state("Study Warm", %{"brightness" => "50"})
      {:ok, scene} = Scenes.create_scene(%{name: "Reading", area_id: area.id})

      {:ok, _components} =
        Scenes.replace_scene_components(scene, [
          %{name: "Desk", light_ids: [covered.id], light_state_id: to_string(light_state.id)}
        ])

      {:ok, _active} = ActiveScenes.set_active(scene)
      State.put(:light, covered.id, %{power: :on, brightness: 50})
      State.put(:light, outside.id, %{power: :on, brightness: 80})

      # Control: the scene owns the level of the light it covers.
      assert {:error, status} =
               ValueStore.put_value(30, kind: :light, id: covered.id, characteristic: :brightness)

      assert is_integer(status)

      result =
        ValueStore.put_value(30, kind: :light, id: outside.id, characteristic: :brightness)

      assert result == :ok,
             "HomeKit answered #{inspect(result)} for the light outside the scene"

      :ok = Writer.flush()
      assert %{brightness: 30} = DesiredState.get(:light, outside.id)
    end
  end

  defp insert_light!(bridge, area, name, extra \\ []) do
    Repo.insert!(
      struct(
        %Light{
          name: name,
          display_name: name,
          source: :hue,
          source_id: "light-#{System.unique_integer([:positive])}",
          bridge_id: bridge.id,
          area_id: area && area.id,
          enabled: true
        },
        extra
      )
    )
  end
end
