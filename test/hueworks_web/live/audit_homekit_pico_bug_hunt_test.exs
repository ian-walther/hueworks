defmodule HueworksWeb.AuditHomeKitPicoBugHuntTest do
  @moduledoc """
  Open findings from the audit of the bug-hunt fixes that need a LiveView: the Integrations
  page's HomeKit accessory count (BH-HK-10), presses from other Picos on a Pico's settings
  page (BH-WEB4-10), and what the Lights page shows after a level is sent to a light that is
  off (BH-SCN-9). See `planning/bug-hunt/01-findings.md`.

  Every test here is tagged `:bug_hunt` and excluded from the default run. Run with:

      mix test test/hueworks_web/live/audit_homekit_pico_bug_hunt_test.exs --only bug_hunt

  Nothing here reaches a bridge, a broker, or the network. HomeKit pairing state and the HAP
  server are stubbed, `:homekit_data_path` points into a temp directory that each test
  creates and removes, and the executor is off.
  """

  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.{AppSettings, Picos, Repo}
  alias Hueworks.Control.{DesiredState, State}
  alias Hueworks.HomeKit.Bridge
  alias Hueworks.Schemas.{Area, Group, GroupLight, HomeKitAccessoryId, Light, Scene}

  defmodule PairingStateStub do
    def paired?(_data_path), do: false
    def clear_pairings(_data_path), do: {:ok, 0}
  end

  # Stands in for the HAP supervisor: starts, and listens on nothing.
  defmodule IdleHAP do
    def start_link(%HAP.AccessoryServer{}), do: Supervisor.start_link([], strategy: :one_for_one)
  end

  @env_keys [
    :homekit_pairing_state_module,
    :homekit_data_path,
    :homekit_hap_module,
    :control_executor_enabled
  ]

  setup do
    previous = Map.new(@env_keys, &{&1, Application.get_env(:hueworks, &1)})

    tmp =
      Path.join(System.tmp_dir!(), "hueworks_audit_live_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)

    Application.put_env(:hueworks, :homekit_pairing_state_module, PairingStateStub)
    Application.put_env(:hueworks, :homekit_data_path, Path.join(tmp, "homekit"))
    Application.put_env(:hueworks, :homekit_hap_module, IdleHAP)
    Application.put_env(:hueworks, :control_executor_enabled, false)

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> restore_app_env(:hueworks, key, value) end)
      File.rm_rf(tmp)
    end)

    :ok
  end

  # -- BH-HK-10 --------------------------------------------------------------------------

  describe "BH-HK-10: the Integrations page counts HomeKit accessories without assigning IDs" do
    # `IntegrationsConfigLive.homekit_accessory_count/0` calls `AccessoryGraph.build/0`, the
    # function the bridge publishes from, and building hands out a permanent accessory ID to
    # every exported entity that has none (`AccessoryIds.assign/2`). So a page view writes
    # those rows, on both renders, with the HomeKit runtime off and no bridge process. The
    # count has to come from a read.
    test "opening the Integrations page writes no accessory IDs", %{conn: conn} do
      insert_exported_lights!(150)

      # Control: nothing has an accessory ID and no bridge process is running to assign one.
      assert Repo.aggregate(HomeKitAccessoryId, :count) == 0
      assert Process.whereis(Bridge) == nil

      {:ok, view, _html} = live(conn, "/config/integrations")

      # Control: the BH-HK-8 warning still shows. 150 exported lights and the bridge itself
      # are 151 accessories.
      assert has_element?(view, "#homekit-integration", "150 accessories")
      assert has_element?(view, "#homekit-accessory-limit", "151")

      written = Repo.aggregate(HomeKitAccessoryId, :count)

      assert written == 0,
             "one view of the Integrations page wrote #{written} homekit_accessory_ids rows"
    end

    # A HomeKit save casts a reload to the bridge and then builds the graph in the page
    # process as well. Both builds hand out IDs for what the save newly exposed: each reads
    # the table and then inserts, with no transaction, so one of them hits a unique index
    # and raises. In the audit's runs the page lost 15 times out of 15; by reading, the
    # bridge process can lose instead, so the test watches both.
    @tag capture_log: true
    test "saving the HomeKit panel with the bridge running leaves the page and the bridge up",
         %{conn: conn} do
      # 140 lights and the bridge are 141 accessories; the ten scenes take it to 151.
      insert_exported_lights!(140)
      insert_scenes!(10)
      {:ok, _settings} = AppSettings.upsert_global(%{homekit_scenes_enabled: false})

      {:ok, bridge} = start_supervised({Bridge, []}, restart: :temporary)
      # The bridge's first build has run: the lights have their IDs.
      _state = :sys.get_state(bridge)
      bridge_monitor = Process.monitor(bridge)

      {:ok, view, _html} = live(conn, "/config/integrations")
      Process.flag(:trap_exit, true)

      save = fn scenes_enabled ->
        try do
          render_submit(view, "save_homekit", %{
            "homekit_bridge_name" => "Audit Bridge",
            "homekit_scenes_enabled" => scenes_enabled
          })

          :page_up
        catch
          :exit, reason -> {:page_crashed, crash_summary(reason)}
        end
      end

      bridge_outcome = fn ->
        receive do
          {:DOWN, ^bridge_monitor, :process, _pid, reason} ->
            {:bridge_crashed, crash_summary(reason)}
        after
          200 ->
            # Lets the bridge finish its rebuild before the test goes on.
            _state = :sys.get_state(bridge)
            :bridge_up
        end
      end

      # Control: a save that exposes nothing new is fine with the bridge running.
      assert {save.("false"), bridge_outcome.()} == {:page_up, :bridge_up}
      assert flash(view)["info"] == "HomeKit bridge settings saved."
      refute has_element?(view, "#homekit-accessory-limit")

      # Control: no scene has an accessory ID yet, so the next save exposes ten new ones.
      refute Enum.any?(
               Repo.all(HomeKitAccessoryId),
               &String.starts_with?(&1.serial_number, "scene-")
             )

      outcome = {save.("true"), bridge_outcome.()}

      assert outcome == {:page_up, :bridge_up},
             "saving \"Expose Scenes\" with the bridge running: #{inspect(outcome)}"

      # BH-HK-8 still holds after a save: the count includes what the save exposed. Dropping
      # the recount after a save is not the fix.
      assert has_element?(view, "#homekit-accessory-limit", "151")
    end
  end

  # -- BH-WEB4-10 ------------------------------------------------------------------------

  describe "BH-WEB4-10: a press on another Pico changes nothing on a Pico's settings page" do
    # BH-WEB4-9 stopped the page from moving to the pressed Pico. The press still falls
    # through to the last clause of `PicoConfigLive.handle_info({:pico_button_press, ...})`,
    # which sets "Detected Pico button press." and, through `reply_with_save_notice/1`,
    # clears whatever error notice is on screen. Anyone using a Pico elsewhere in the house
    # does this to the page. The words are in the page's markup whatever its state, so the
    # tests read the flash and not the HTML.
    test "a press on another Pico leaves an error notice on the settings page", %{conn: conn} do
      %{bridge: bridge, pico: pico, second_pico: second_pico, light: light, other_area: other} =
        pico_world()

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/picos/#{pico.id}")

      # Control: a press on the page's own Pico is acknowledged, as today.
      press(pico, hd(pico.buttons))
      render(view)
      assert flash(view) == %{"info" => "Detected Pico button press."}

      # An error notice the owner is reading: a configured Pico cannot change Areas.
      {:ok, _pico} =
        Picos.save_control_group(pico, %{
          "name" => "Cans",
          "group_ids" => [],
          "light_ids" => [light.id]
        })

      render_change(view, "save_area_override", %{"area_id" => Integer.to_string(other.id)})
      notice = flash(view)

      # Control: the error is on screen.
      assert %{"error" => "Clear this Pico's control groups" <> _rest} = notice
      refute Map.has_key?(notice, "info")

      press(second_pico, hd(second_pico.buttons))
      render(view)

      assert flash(view) == notice,
             "a press on another Pico changed the notices on this Pico's settings page " <>
               "from #{inspect(notice)} to #{inspect(flash(view))}"
    end

    test "a press on another Pico shows no notice on the settings page", %{conn: conn} do
      %{bridge: bridge, pico: pico, second_pico: second_pico} = pico_world()
      path = "/config/bridges/#{bridge.id}/picos/#{pico.id}"

      # Control: a press on the page's own Pico is acknowledged, as today.
      {:ok, own_view, _html} = live(conn, path)
      press(pico, hd(pico.buttons))
      render(own_view)
      assert flash(own_view) == %{"info" => "Detected Pico button press."}

      {:ok, view, _html} = live(conn, path)

      # Control: a page that has just been opened shows no notice.
      assert flash(view) == %{}

      press(second_pico, hd(second_pico.buttons))
      render(view)

      assert flash(view) == %{},
             "a press on another Pico put #{inspect(flash(view))} on this Pico's settings page"
    end
  end

  # -- BH-SCN-9 --------------------------------------------------------------------------

  describe "BH-SCN-9: a level sent from the Lights page to a light that is off shows it on" do
    # Since BH-SCN-5 a brightness or temperature sent to a light that is off switches it on,
    # but `LightsLive.Actions.dispatch/3` still answers with only the level it was given
    # (`%{brightness: 40}`), so the card's On/Off button keeps showing "off" until the bridge
    # reports. A click on it in that window sends "on" again instead of "off". The
    # colour clauses of the same function already answer with `power: :on`. The Control page
    # shows results from the same function.
    test "a brightness or temperature sent to an off light or group shows its card on at once",
         %{conn: conn} do
      area = Repo.insert!(%Area{name: "Den"})

      bridge =
        insert_bridge!(%{
          name: "Hue Bridge",
          type: :hue,
          host: "192.0.2.90",
          credentials: %{"api_key" => "test"}
        })

      dimmed = insert_light!(bridge, area, "Dimmed Lamp")
      warmed = insert_light!(bridge, area, "Warmed Lamp")
      colored = insert_light!(bridge, area, "Colored Lamp")
      member_a = insert_light!(bridge, area, "Pair A")
      member_b = insert_light!(bridge, area, "Pair B")
      member_c = insert_light!(bridge, area, "Warm Pair A")
      member_d = insert_light!(bridge, area, "Warm Pair B")

      group = insert_group!(bridge, area, "Pair", [member_a, member_b])
      warm_group = insert_group!(bridge, area, "Warm Pair", [member_c, member_d])
      lights = [dimmed, warmed, colored, member_a, member_b, member_c, member_d]

      # Every light was switched off through HueWorks and reports off.
      for light <- lights do
        DesiredState.put(:light, light.id, %{power: :off})
        State.put(:light, light.id, %{power: :off})
      end

      {:ok, view, _html} = live(conn, "/lights")

      shows_on? = fn kind, id ->
        has_element?(view, "##{kind}-#{id} button.hw-button-on[phx-click='toggle']")
      end

      cards = [
        {"light brightness", "light", dimmed.id},
        {"light temperature", "light", warmed.id},
        {"group brightness", "group", group.id},
        {"group temperature", "group", warm_group.id}
      ]

      # Control: every card starts off.
      refute shows_on?.("light", colored.id)
      assert Enum.filter(cards, fn {_label, kind, id} -> shows_on?.(kind, id) end) == []

      # Control: a colour, whose result already carries the power, shows its card on at once.
      render_hook(view, "set_color", %{
        "type" => "light",
        "id" => Integer.to_string(colored.id),
        "hue" => "0",
        "saturation" => "100"
      })

      assert shows_on?.("light", colored.id)

      render_hook(view, "set_brightness", %{
        "type" => "light",
        "id" => Integer.to_string(dimmed.id),
        "level" => "40"
      })

      render_hook(view, "set_color_temp", %{
        "type" => "light",
        "id" => Integer.to_string(warmed.id),
        "kelvin" => "2700"
      })

      render_hook(view, "set_brightness", %{
        "type" => "group",
        "id" => Integer.to_string(group.id),
        "level" => "40"
      })

      render_hook(view, "set_color_temp", %{
        "type" => "group",
        "id" => Integer.to_string(warm_group.id),
        "kelvin" => "2700"
      })

      # Control: each command did switch its lights on (BH-SCN-5).
      for light <- [dimmed, warmed, member_a, member_b, member_c, member_d] do
        assert %{power: :on} = DesiredState.get(:light, light.id)
      end

      still_off = for {label, kind, id} <- cards, not shows_on?.(kind, id), do: label

      assert still_off == [],
             "these cards still show their target off after a level switched it on: " <>
               inspect(still_off)
    end
  end

  # -- fixtures --------------------------------------------------------------------------

  defp insert_exported_lights!(count) do
    area = Repo.insert!(%Area{name: "House #{System.unique_integer([:positive])}"})

    bridge =
      insert_bridge!(%{
        type: :hue,
        name: "Hue",
        host: "192.0.2.80",
        credentials: %{"api_key" => "synthetic"}
      })

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    rows =
      for index <- 1..count do
        %{
          name: "bulk#{index}",
          source: :hue,
          source_id: "bulk#{index}",
          bridge_id: bridge.id,
          area_id: area.id,
          homekit_export_mode: :switch,
          enabled: true,
          inserted_at: now,
          updated_at: now
        }
      end

    Repo.insert_all(Light, rows)
    :ok
  end

  defp insert_scenes!(count) do
    area = Repo.insert!(%Area{name: "Scenes #{System.unique_integer([:positive])}"})
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    rows =
      for index <- 1..count do
        %{name: "Scene #{index}", area_id: area.id, inserted_at: now, updated_at: now}
      end

    Repo.insert_all(Scene, rows)
    :ok
  end

  defp insert_group!(bridge, area, name, members) do
    group =
      Repo.insert!(%Group{
        name: name,
        display_name: name,
        source: :hue,
        source_id: "group-#{System.unique_integer([:positive])}",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        reported_min_kelvin: 2000,
        reported_max_kelvin: 6500
      })

    for member <- members do
      Repo.insert!(%GroupLight{group_id: group.id, light_id: member.id})
    end

    group
  end

  defp insert_light!(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      display_name: name,
      source: :hue,
      source_id: "light-#{System.unique_integer([:positive])}",
      bridge_id: bridge.id,
      area_id: area.id,
      supports_temp: true,
      supports_color: true,
      reported_min_kelvin: 2000,
      reported_max_kelvin: 6500,
      enabled: true
    })
  end

  # A Caseta bridge with two five-button Picos in one Area, a light in that Area, and a
  # second Area, created through the Pico sync from a raw snapshot.
  defp pico_world do
    unique = System.unique_integer([:positive])
    area = Repo.insert!(%Area{name: "Kitchen #{unique}"})
    other_area = Repo.insert!(%Area{name: "Dining #{unique}"})

    bridge =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta #{unique}",
        host: "192.0.2.#{rem(unique, 200) + 20}",
        credentials: %{"cert_path" => "a", "key_path" => "b", "cacert_path" => "c"},
        enabled: true,
        import_complete: true
      })

    light =
      Repo.insert!(%Light{
        name: "Kitchen Cans",
        source: :caseta,
        source_id: "42",
        bridge_id: bridge.id,
        area_id: area.id,
        enabled: true
      })

    raw = %{
      lights: [%{zone_id: "42", area_id: "100", name: "Kitchen / Cans"}],
      pico_buttons:
        for {device_id, name, prefix} <- [
              {"device-1", "Kitchen Pico", "1"},
              {"device-2", "Kitchen Door Pico", "2"}
            ],
            number <- 2..6 do
          %{
            button_id: "#{prefix}#{number}",
            button_number: number,
            parent_device_id: device_id,
            device_name: name,
            area_id: "100"
          }
        end
    }

    {:ok, picos} = Picos.sync_bridge_picos(bridge, raw)

    %{
      bridge: bridge,
      area: area,
      other_area: other_area,
      light: light,
      pico: Enum.find(picos, &(&1.source_id == "device-1")),
      second_pico: Enum.find(picos, &(&1.source_id == "device-2"))
    }
  end

  # What the bridge's event stream broadcasts for a button press.
  defp press(pico, button) do
    Phoenix.PubSub.broadcast(
      Hueworks.PubSub,
      Picos.topic(),
      {:pico_button_press, pico.id, button.source_id}
    )
  end

  defp flash(view) do
    %{socket: %Phoenix.LiveView.Socket{assigns: assigns}} = :sys.get_state(view.pid)
    assigns.flash
  end

  defp crash_summary({{%{__struct__: struct} = error, _stack}, _call}),
    do: {struct, error |> Exception.message() |> String.slice(0, 160)}

  defp crash_summary({%{__struct__: struct} = error, _stack}),
    do: {struct, error |> Exception.message() |> String.slice(0, 160)}

  defp crash_summary(reason), do: reason |> inspect() |> String.slice(0, 160)
end
