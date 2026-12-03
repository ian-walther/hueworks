defmodule Hueworks.BootResilienceBugHuntTest do
  @moduledoc """
  Failing reproductions for the boot-and-restart sweep (BOOT) of the bug hunt.
  Excluded from the default run; use
  `mix test test/hueworks/boot_resilience_bug_hunt_test.exs --only bug_hunt`.

  "After a restart" in these tests means the state every boot starts from: the
  in-memory desired state (`Hueworks.Control.DesiredState`) holds nothing for a
  light until HueWorks commands it, while observed state is filled in by the
  bridge bootstrap. The same state exists for any light that has only ever been
  switched from outside HueWorks since the last boot.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.Control.Apply, as: ControlApply
  alias Hueworks.Control.{CasetaPayload, HomeAssistantPayload, HuePayload, Z2MPayload}
  alias Hueworks.Control.{DesiredState, State}
  alias Hueworks.Lights.ManualControl
  alias Hueworks.Picos
  alias Hueworks.Schemas.{Area, Light, PicoButton, PicoDevice}

  # -- fixtures ---------------------------------------------------------------

  defp insert_test_bridge(type, host) do
    credentials =
      case type do
        :hue ->
          %{"api_key" => "synthetic-key"}

        :caseta ->
          %{
            "cert_path" => "/nonexistent/caseta.crt",
            "key_path" => "/nonexistent/caseta.key",
            "cacert_path" => "/nonexistent/caseta-ca.crt"
          }

        _ ->
          %{}
      end

    insert_bridge!(%{
      name: "Bridge #{type} #{System.unique_integer([:positive])}",
      type: type,
      host: host,
      credentials: credentials
    })
  end

  defp insert_light(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: bridge.type,
      source_id: "src-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id,
      supports_temp: true,
      enabled: true
    })
  end

  defp insert_toggle_button(device, source_id, slot, light) do
    %PicoButton{}
    |> PicoButton.changeset(%{
      pico_device_id: device.id,
      source_id: source_id,
      button_number: slot + 2,
      slot_index: slot,
      action_type: "toggle_any_on",
      action_config: %{"light_ids" => [light.id]},
      enabled: true
    })
    |> Repo.insert!()
  end

  # What the planner and the light's own payload encoder would send for a plan
  # diff, reduced to one question: does the bridge get told to switch the light on?
  defp switches_light_on?(area, light, plan_diff) do
    area.id
    |> ControlApply.build_plan(plan_diff,
      origin: :manual,
      force_dispatch_light_ids: [light.id],
      group_candidate_light_ids: [light.id]
    )
    |> Enum.any?(fn action -> payload_switches_on?(light, action.desired) end)
  end

  defp payload_switches_on?(%Light{source: :hue}, desired) do
    match?(%{"on" => true}, HuePayload.action_payload({:set_state, desired}, %{}))
  end

  defp payload_switches_on?(%Light{source: :z2m} = light, desired) do
    match?(%{"state" => "ON"}, Z2MPayload.action_payload({:set_state, desired}, light, %{}))
  end

  defp payload_switches_on?(%Light{source: :ha} = light, desired) do
    match?(
      {"turn_on", _payload},
      HomeAssistantPayload.action_payload({:set_state, desired}, light, %{})
    )
  end

  defp payload_switches_on?(%Light{source: :caseta} = light, desired) do
    case CasetaPayload.action_payload({:set_state, desired}, light, %{}) do
      {%{"Body" => %{"Command" => %{"Parameter" => [%{"Value" => level}]}}}, _transition_ms} ->
        level > 0

      _ ->
        false
    end
  end

  # -- BH-SCN-5 (level-only command, warm and cold) ----------------------------------

  describe "BH-SCN-5: a level sent to a light that is off switches it on before and after a restart" do
    test "brightness sent to an off light switches it on whether or not HueWorks holds a desired state for it" do
      area = Repo.insert!(%Area{name: "Den"})

      outcomes =
        for type <- [:hue, :z2m, :ha, :caseta], into: %{} do
          bridge = insert_test_bridge(type, "192.0.2.#{10 + :erlang.phash2(type, 100)}")

          # "known": HueWorks switched this light off earlier in this run.
          known = insert_light(bridge, area, "Known #{type}")
          State.put(:light, known.id, %{power: :off})
          DesiredState.put(:light, known.id, %{power: :off})

          # "after restart": the bridge reports it off, and HueWorks has not
          # commanded it since boot, so there is no desired state at all.
          fresh = insert_light(bridge, area, "Fresh #{type}")
          State.put(:light, fresh.id, %{power: :off})
          assert DesiredState.get(:light, fresh.id) == nil

          assert {:ok, known_diff} =
                   ManualControl.apply_updates(area.id, [known.id], %{brightness: 40})

          assert {:ok, fresh_diff} =
                   ManualControl.apply_updates(area.id, [fresh.id], %{brightness: 40})

          {type,
           %{
             known: switches_light_on?(area, known, known_diff),
             after_restart: switches_light_on?(area, fresh, fresh_diff)
           }}
        end

      # A manual level sent to an off light switches it on (Ian, 2026-11-29). After a
      # restart that already happens; with a stored `power: :off` the level is dropped.
      assert outcomes ==
               Map.new([:caseta, :ha, :hue, :z2m], &{&1, %{known: true, after_restart: true}}),
             "a brightness command to an off light must switch it on whether or not " <>
               "HueWorks holds a desired state for it; switched-on by bridge type: " <>
               inspect(outcomes)
    end

    test "a level sent to several lights at once brings on the ones that were off" do
      area = Repo.insert!(%Area{name: "Den"})
      bridge = insert_test_bridge(:hue, "192.0.2.60")

      lit = insert_light(bridge, area, "Lit Lamp")
      State.put(:light, lit.id, %{power: :on, brightness: 80, kelvin: 3000})
      DesiredState.put(:light, lit.id, %{power: :on, brightness: 80, kelvin: 3000})

      dark = insert_light(bridge, area, "Dark Lamp")
      State.put(:light, dark.id, %{power: :off})
      DesiredState.put(:light, dark.id, %{power: :off})

      # What the Lights page sends for a group's brightness slider: one level, no power,
      # for every member.
      assert {:ok, _diff} =
               ManualControl.apply_updates(area.id, [lit.id, dark.id], %{brightness: 40})

      # Control: the lamp that was on takes the level and keeps the rest.
      assert %{power: :on, brightness: 40, kelvin: 3000} = DesiredState.get(:light, lit.id)

      # Every member comes on at the level, including one switched off by hand
      # (Ian, 2026-11-29). Today the level is dropped for it and it stays off.
      assert %{power: :on, brightness: 40} = DesiredState.get(:light, dark.id)
    end
  end

  # -- BH-BOOT-2 ---------------------------------------------------------------

  describe "BH-BOOT-2: a Pico toggle reads a light that is on as on" do
    test "a toggle switches off a light that is on after its brightness was changed following a restart" do
      area = Repo.insert!(%Area{name: "Kitchen"})
      hue = insert_test_bridge(:hue, "192.0.2.40")
      caseta = insert_test_bridge(:caseta, "192.0.2.41")

      device =
        Repo.insert!(%PicoDevice{
          bridge_id: caseta.id,
          area_id: area.id,
          source_id: "pico-device-1",
          name: "Kitchen Pico",
          hardware_profile: "5_button",
          metadata: %{}
        })

      known = insert_light(hue, area, "Known Lamp")
      untouched = insert_light(hue, area, "Untouched Lamp")
      dimmed = insert_light(hue, area, "Dimmed Lamp")
      insert_toggle_button(device, "1", 0, known)
      insert_toggle_button(device, "2", 1, untouched)
      insert_toggle_button(device, "3", 2, dimmed)

      # Control 1: HueWorks switched the lamp on itself, then dimmed it. The
      # toggle reads it as on and switches it off.
      State.put(:light, known.id, %{power: :on, brightness: 80})
      DesiredState.put(:light, known.id, %{power: :on, brightness: 80})
      assert {:ok, _} = ManualControl.apply_updates(area.id, [known.id], %{brightness: 40})
      assert :handled = Picos.handle_button_press(caseta.id, "1")
      assert DesiredState.get(:light, known.id)[:power] == :off

      # Control 2: after a restart, a lamp the bridge reports on and HueWorks has
      # not touched. With no desired state the toggle falls back to observed
      # state and switches it off.
      State.put(:light, untouched.id, %{power: :on, brightness: 80})
      assert DesiredState.get(:light, untouched.id) == nil
      assert :handled = Picos.handle_button_press(caseta.id, "2")
      assert DesiredState.get(:light, untouched.id)[:power] == :off

      # The case: the same lamp state after a restart, but the user first moves
      # its brightness slider (Lights page, API, HomeKit, or Home Assistant all
      # call ManualControl.apply_updates/4 with the level alone).
      State.put(:light, dimmed.id, %{power: :on, brightness: 80})
      assert DesiredState.get(:light, dimmed.id) == nil
      assert {:ok, _} = ManualControl.apply_updates(area.id, [dimmed.id], %{brightness: 40})
      # The bridge confirms the new level; the lamp is still on.
      State.put(:light, dimmed.id, %{power: :on, brightness: 40})

      assert :handled = Picos.handle_button_press(caseta.id, "3")

      assert DesiredState.get(:light, dimmed.id)[:power] == :off,
             "the lamp was on at 40% and the toggle did not switch it off; desired state " <>
               "after the press is #{inspect(DesiredState.get(:light, dimmed.id))}"
    end

    test "a toggle reads a desired state with no power key from observed state" do
      area = Repo.insert!(%Area{name: "Pantry"})
      hue = insert_test_bridge(:hue, "192.0.2.42")
      caseta = insert_test_bridge(:caseta, "192.0.2.43")

      device =
        Repo.insert!(%PicoDevice{
          bridge_id: caseta.id,
          area_id: area.id,
          source_id: "pico-device-2",
          name: "Pantry Pico",
          hardware_profile: "5_button",
          metadata: %{}
        })

      lamp = insert_light(hue, area, "Pantry Lamp")
      insert_toggle_button(device, "1", 0, lamp)

      # A desired state that says nothing about power, as a path other than a manual
      # level command can leave it, for a lamp the bridge reports on.
      DesiredState.put(:light, lamp.id, %{brightness: 40})
      State.put(:light, lamp.id, %{power: :on, brightness: 40})

      assert :handled = Picos.handle_button_press(caseta.id, "1")
      assert DesiredState.get(:light, lamp.id) == %{power: :off}
    end
  end

  # -- BH-BOOT-3 ---------------------------------------------------------------

  describe "BH-BOOT-3: desired state survives a restart of the observed-state process" do
    @tag capture_log: true
    test "a command issued while Control.State is down does not take DesiredState with it" do
      area = Repo.insert!(%Area{name: "Hall"})
      bridge = insert_test_bridge(:hue, "192.0.2.50")
      commanded = insert_light(bridge, area, "Commanded")
      bystander = insert_light(bridge, area, "Bystander")

      DesiredState.put(:light, bystander.id, %{power: :on, brightness: 55})

      desired_pid = Process.whereis(DesiredState)
      monitor = Process.monitor(desired_pid)

      # The gap a crash of Control.State opens: its ETS tables die with it and
      # exist again only when the supervisor's restart has run init/1. Stopping
      # the child through its supervisor holds that gap open deterministically.
      :ok = Supervisor.terminate_child(Hueworks.Supervisor, State)

      on_exit(fn ->
        if Process.whereis(State) == nil do
          Supervisor.restart_child(Hueworks.Supervisor, State)
        end
      end)

      # Control: /health reports the missing process honestly.
      assert %{ready?: false, body: %{runtime: %{control_state: "error"}}} =
               Hueworks.Health.status()

      _result =
        try do
          ManualControl.apply_updates(area.id, [commanded.id], %{power: :on, brightness: 30})
        rescue
          error -> {:raised, error}
        catch
          :exit, reason -> {:exit, reason}
        end

      {:ok, _pid} = Supervisor.restart_child(Hueworks.Supervisor, State)

      refute_receive {:DOWN, ^monitor, :process, ^desired_pid, _reason}, 200

      assert DesiredState.get(:light, bystander.id) == %{power: :on, brightness: 55}
    end
  end

  describe "BH-BOOT-3: readers of the control and HomeKit caches miss while a table is absent" do
    @tag capture_log: true
    test "every reader answers its miss value while its owner is stopped" do
      children = [State, DesiredState, Hueworks.HomeKit.ValueCache]

      on_exit(fn ->
        for child <- children, Process.whereis(child) == nil do
          Supervisor.restart_child(Hueworks.Supervisor, child)
        end
      end)

      for child <- Enum.reverse(children) do
        :ok = Supervisor.terminate_child(Hueworks.Supervisor, child)
      end

      assert State.get(:light, 1) == nil
      assert State.observation_version(:light, 1) == nil
      assert State.observed_at(:light, 1) == nil
      assert DesiredState.get(:light, 1) == nil
      assert DesiredState.revision(:light, 1) == 0
      assert DesiredState.updated_at(:light, 1) == nil
      assert Hueworks.HomeKit.ValueCache.get(:light, 1, :on) == :miss

      for child <- children do
        {:ok, _pid} = Supervisor.restart_child(Hueworks.Supervisor, child)
      end
    end
  end

  # -- BH-BOOT-4 ---------------------------------------------------------------

  describe "BH-BOOT-4: a release does not poll data.iana.org for timezone updates" do
    test "the production configuration turns tzdata's network autoupdate off" do
      # config/test.exs disables it (line 29); nothing else mentions it, so a
      # release runs with tzdata's default, `autoupdate: :enabled`.
      prod = Config.Reader.read!("config/config.exs", env: :prod)

      assert get_in(prod, [:tzdata, :autoupdate]) == :disabled,
             "config for :prod sets tzdata to #{inspect(prod[:tzdata])}; the library default " <>
               "is autoupdate: :enabled"
    end
  end
end
