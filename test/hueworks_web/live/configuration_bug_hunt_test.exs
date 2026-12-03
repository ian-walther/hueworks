defmodule HueworksWeb.ConfigurationBugHuntTest do
  @moduledoc """
  Bug-hunt tests for the configuration LiveViews (chunk WEB-4): the Config overview, General,
  Integrations, Pico configuration, and external-scene mapping pages.

  Every test here is tagged `:bug_hunt` and excluded from the default run. Run with:

      mix test test/hueworks_web/live/configuration_bug_hunt_test.exs --only bug_hunt

  Nothing here reaches a bridge, a broker, or the network. HomeKit pairing state, the postal
  lookup, and the Caseta fetcher are stubbed, and `:homekit_data_path` and `:credentials_root`
  point into a temp directory that each test creates and removes.
  """

  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.{AppSettings, ExternalScenes, Picos, Repo, Scenes}
  alias Hueworks.Schemas.{AppSetting, Area, Light, PicoButton, PicoDevice}

  defmodule PairingStateStub do
    def paired?(_data_path), do: false
    def clear_pairings(_data_path), do: {:ok, 0}
  end

  defmodule PostalCodeLookupStub do
    def lookup(_country_code, _postal_code), do: {:error, :not_found}
  end

  defmodule CasetaPicoFetcherStub do
    def fetch_for_bridge(_bridge), do: raise("no test here syncs through the fetcher")
  end

  defmodule FakeHomeAssistant do
    @moduledoc false
    @behaviour Plug

    def init(opts), do: opts

    def call(conn, opts) do
      conn
      |> WebSockAdapter.upgrade(__MODULE__.Connection, opts, timeout: 60_000)
      |> Plug.Conn.halt()
    end

    defmodule Connection do
      @moduledoc false
      @behaviour WebSock

      def init(opts), do: {:push, {:text, ~s({"type":"auth_required"})}, opts}

      def handle_in({text, [opcode: :text]}, state) do
        reply =
          case Jason.decode!(text) do
            %{"type" => "auth"} ->
              %{"type" => "auth_ok"}

            %{"id" => id, "type" => "get_states"} ->
              case Application.fetch_env!(:hueworks, :web4_fake_ha_states) do
                {:ok, states} ->
                  %{"id" => id, "type" => "result", "success" => true, "result" => states}

                {:error, error} ->
                  %{"id" => id, "type" => "result", "success" => false, "error" => error}
              end

            %{"id" => id} ->
              %{"id" => id, "type" => "result", "success" => true, "result" => []}
          end

        {:push, {:text, Jason.encode!(reply)}, state}
      end

      def handle_info(_message, state), do: {:ok, state}
      def terminate(_reason, _state), do: :ok
    end
  end

  @env_keys [
    :homekit_pairing_state_module,
    :homekit_data_path,
    :credentials_root,
    :postal_code_lookup_module,
    :caseta_pico_fetcher,
    :web4_fake_ha_states
  ]

  setup do
    previous = Map.new(@env_keys, &{&1, Application.get_env(:hueworks, &1)})

    tmp =
      Path.join(System.tmp_dir!(), "hueworks_web4_hunt_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)

    Application.put_env(:hueworks, :homekit_pairing_state_module, PairingStateStub)
    Application.put_env(:hueworks, :homekit_data_path, Path.join(tmp, "homekit"))
    Application.put_env(:hueworks, :credentials_root, Path.join(tmp, "credentials"))
    Application.put_env(:hueworks, :postal_code_lookup_module, PostalCodeLookupStub)
    Application.put_env(:hueworks, :caseta_pico_fetcher, CasetaPicoFetcherStub)

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> restore_app_env(:hueworks, key, value) end)
      File.rm_rf(tmp)
    end)

    {:ok, tmp: tmp}
  end

  describe "Pico configuration held open in two tabs (PicoConfigLive)" do
    # Tab B has the Pico's page open. Tab A then creates a control group, puts a light in it,
    # and binds a button to it. Nothing tells tab B: the page subscribes only to button presses.
    # Tab B then presses "New Control Group".
    test "a control group saved in another tab survives a control group created from an older page",
         %{conn: conn} do
      %{bridge: bridge, pico: pico, light: light} = pico_world()
      path = "/config/bridges/#{bridge.id}/picos/#{pico.id}"

      {:ok, older_tab, _html} = live(conn, path)
      {:ok, newer_tab, _html} = live(conn, path)

      %{group_id: group_id, button: button} = configure_pico(newer_tab, pico, light)

      # Control: tab A's work is saved, and the bound button names tab A's control group.
      assert [%{"id" => ^group_id, "light_ids" => light_ids}] = stored_control_groups(pico)
      assert light_ids == [light.id]
      assert bound_group_ids(button) == [group_id]

      older_tab |> element("button[phx-click='create_control_group']") |> render_click()

      groups = stored_control_groups(pico)

      assert Enum.any?(groups, &(&1["id"] == group_id)),
             "the control group saved in the other tab is gone; stored control groups are now " <>
               inspect(groups)

      assert Enum.all?(bound_group_ids(button), &(&1 in Enum.map(groups, fn g -> g["id"] end)))
    end

    # Same root through "Delete": the older page lists one control group and deletes it; the
    # second control group, added in the other tab after the older page loaded, goes with it.
    test "deleting a control group from an older page leaves the other control groups in place",
         %{conn: conn} do
      %{bridge: bridge, pico: pico, light: light} = pico_world()
      path = "/config/bridges/#{bridge.id}/picos/#{pico.id}"

      {:ok, newer_tab, _html} = live(conn, path)
      newer_tab |> element("button[phx-click='create_control_group']") |> render_click()
      [%{"id" => first_id}] = stored_control_groups(pico)

      {:ok, older_tab, _html} = live(conn, path)

      newer_tab |> element("button[phx-click='create_control_group']") |> render_click()

      second_id =
        pico |> stored_control_groups() |> Enum.map(& &1["id"]) |> List.delete(first_id) |> hd()

      render_change(newer_tab, "select_control_group_entity", %{
        "entity" => "light",
        "id" => Integer.to_string(light.id)
      })

      # Control: both groups are stored, the second one with its light.
      assert [first_id, second_id] |> Enum.sort() ==
               pico |> stored_control_groups() |> Enum.map(& &1["id"]) |> Enum.sort()

      older_tab
      |> element("button[phx-click='delete_control_group'][phx-value-id='#{first_id}']")
      |> render_click()

      assert [%{"id" => ^second_id, "light_ids" => light_ids}] = stored_control_groups(pico)
      assert light_ids == [light.id]
    end

    # The page refuses to move a configured Pico to another Area (control below). That rule is
    # checked in the LiveView against the struct the page loaded, so an older page does not
    # know the Pico is configured.
    test "an older page cannot move a Pico that was configured in another tab", %{conn: conn} do
      %{bridge: bridge, pico: pico, light: light, area: area, other_area: other_area} =
        pico_world()

      path = "/config/bridges/#{bridge.id}/picos/#{pico.id}"

      {:ok, older_tab, _html} = live(conn, path)
      {:ok, newer_tab, _html} = live(conn, path)

      %{group_id: group_id, button: button} = configure_pico(newer_tab, pico, light)

      # Control: a page that knows about the configuration refuses the move and says why.
      html =
        render_change(newer_tab, "save_area_override", %{
          "area_id" => Integer.to_string(other_area.id)
        })

      assert html =~ "Clear this Pico&#39;s control groups and button bindings before changing"
      assert Repo.get!(PicoDevice, pico.id).area_id == area.id

      older_tab
      |> form("form[phx-change='save_area_override']", %{
        "area_id" => Integer.to_string(other_area.id)
      })
      |> render_change()

      # The button assertion is the control that tab A's binding is still stored.
      assert bound_group_ids(button) == [group_id]

      assert %{
               area_id: Repo.get!(PicoDevice, pico.id).area_id,
               control_group_ids: Enum.map(stored_control_groups(pico), & &1["id"])
             } == %{area_id: area.id, control_group_ids: [group_id]}
    end
  end

  describe "a Pico removed while its page is open (PicoConfigLive)" do
    # Another tab runs "Sync Picos" after the Pico was unpaired from the Caseta bridge, so its
    # row is gone. Each action the open page still offers is tried on a freshly mounted page.
    @tag capture_log: true
    test "every action on a Pico that a sync has removed leaves the page running", %{conn: conn} do
      actions = [
        rename: fn view ->
          view |> element("button[phx-click='edit_pico_display_name']") |> render_click()

          view
          |> form("form[phx-submit='save_pico_display_name']", %{"display_name" => "Hall"})
          |> render_submit()
        end,
        new_control_group: fn view ->
          view |> element("button[phx-click='create_control_group']") |> render_click()
        end,
        set_area: fn view ->
          view
          |> form("form[phx-change='save_area_override']")
          |> render_change(%{"area_id" => ""})
        end,
        clear_config: fn view ->
          view |> element("button[phx-click='clear_pico_config']") |> render_click()
        end
      ]

      Process.flag(:trap_exit, true)

      results =
        for {name, action} <- actions do
          %{bridge: bridge, pico: pico} = pico_world()
          {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/picos/#{pico.id}")

          # Control: the page is showing the Pico before the other tab's sync.
          assert render(view) =~ "Configure Pico"

          {:ok, []} = Picos.sync_bridge_picos(bridge, %{lights: [], pico_buttons: []})
          assert Repo.get(PicoDevice, pico.id) == nil

          result =
            try do
              action.(view)
              :ok
            catch
              :exit, reason -> {:crashed, crash_summary(reason)}
            end

          {name, result}
        end

      crashed = Enum.reject(results, fn {_name, result} -> result == :ok end)
      assert crashed == [], "the Pico page crashed on: " <> inspect(crashed, limit: :infinity)
    end
  end

  describe "button learning (PicoConfigLive)" do
    # Two Picos share an Area. The owner arms "Assign by press" on the first Pico's page for a
    # scene. Someone presses a button on the second Pico twice (on, then on again). The first
    # press moves the page to the second Pico; the second press is then taken as the answer.
    # Ian, 2026-11-29: a Pico's settings page stays on its Pico when a different Pico is
    # pressed. Press-to-open belongs to the list page's detect mode.
    test "a press on another Pico leaves the settings page where it is", %{conn: conn} do
      %{bridge: bridge, pico: pico, second_pico: second_pico} = pico_world(second_pico?: true)

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/picos/#{pico.id}")
      selected = fn -> :sys.get_state(view.pid).socket.assigns.selected_pico.id end

      # Control: the page is showing the first Pico.
      assert selected.() == pico.id

      press(second_pico, hd(second_pico.buttons))
      render(view)

      assert selected.() == pico.id
    end

    test "learning armed on one Pico's page does not bind a button on another Pico", %{
      conn: conn
    } do
      %{bridge: bridge, pico: pico, second_pico: second_pico, area: area} =
        pico_world(second_pico?: true)

      {:ok, scene} = Scenes.create_scene(%{name: "Dinner", area_id: area.id})

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/picos/#{pico.id}")

      view
      |> form("#pico-binding-editor-form", %{"action" => "activate_scene"})
      |> render_change()

      view
      |> form("#pico-binding-editor-form", %{
        "action" => "activate_scene",
        "target_id" => Integer.to_string(scene.id)
      })
      |> render_change()

      html = view |> element("#pico-start-button-learning") |> render_click()
      assert html =~ "Waiting for press"

      other_button = hd(second_pico.buttons)

      # Control: the second Pico's button has no binding.
      assert Repo.get!(PicoButton, other_button.id).action_type == nil

      # Two presses on the other Pico: today the first moves the page to it with learning
      # still armed, and the second binds its button.
      press(second_pico, other_button)
      render(view)
      press(second_pico, other_button)
      render(view)

      assert Repo.get!(PicoButton, other_button.id).action_type == nil,
             "a button on the other Pico was bound to the action armed for the first Pico"

      assert :sys.get_state(view.pid).socket.assigns.selected_pico.id == pico.id
    end
  end

  describe "pages that read HomeKit pairing state while mounting" do
    # BH-HK-4 inferred that the Config and Integrations pages die when the HomeKit data path
    # cannot be opened. Here the real pairing state reads a path under a regular file. The
    # request runs in its own unlinked process because the failure is an exit signal.
    for {label, path} <- [
          {"Config overview", "/config"},
          {"Integrations", "/config/integrations"}
        ] do
      test "the #{label} page renders when the HomeKit data path cannot be opened", %{tmp: tmp} do
        Application.put_env(
          :hueworks,
          :homekit_pairing_state_module,
          Hueworks.HomeKit.PairingState
        )

        # Control: with a usable, empty data path the page renders.
        assert run_unlinked(fn -> get(build_conn(), unquote(path)).status end) ==
                 {:returned, 200}

        blocker = Path.join(tmp, "not_a_directory")
        File.write!(blocker, "a regular file")
        Application.put_env(:hueworks, :homekit_data_path, Path.join(blocker, "homekit"))

        assert run_unlinked(fn -> get(build_conn(), unquote(path)).status end) ==
                 {:returned, 200}
      end
    end
  end

  describe "\"Sync HA scenes\" on the external-scene page (ExternalSceneConfigLive)" do
    # BH-IMPF-4 lists this page as an untested entry point. A loopback websocket server stands
    # in for Home Assistant: it accepts the login, and answers `get_states` with whatever the
    # test has set, first a scene list and then a `success: false` result.
    test "a sync whose state read fails reports the failure and leaves mapped scenes enabled",
         %{conn: conn} do
      server =
        start_supervised!(
          {Bandit,
           plug: {__MODULE__.FakeHomeAssistant, []}, ip: :loopback, port: 0, startup_log: false}
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)

      bridge =
        insert_bridge!(%{
          type: :ha,
          name: "Home Assistant",
          host: "127.0.0.1:#{port}",
          credentials: %{"token" => "synthetic-token"},
          import_complete: true,
          enabled: true
        })

      area = Repo.insert!(%Area{name: "Living"})
      {:ok, scene} = Scenes.create_scene(%{name: "Movie", area_id: area.id})

      Application.put_env(
        :hueworks,
        :web4_fake_ha_states,
        {:ok,
         [
           %{
             "entity_id" => "scene.movie_time",
             "state" => "unknown",
             "attributes" => %{"friendly_name" => "Movie Time"}
           }
         ]}
      )

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/external-scenes")
      html = view |> element("button[phx-click='sync_external_scenes']") |> render_click()

      # Control: a healthy read syncs the scene, and it can be mapped.
      assert html =~ "Home Assistant scenes synced."

      assert [%{enabled: true} = external] =
               ExternalScenes.list_external_scenes_for_bridge(bridge.id)

      view
      |> form("div#external-scene-#{external.id} form", %{
        "scene_id" => Integer.to_string(scene.id),
        "enabled" => "true"
      })
      |> render_submit()

      assert [%{enabled: true, mapping: %{scene_id: scene_id}}] =
               ExternalScenes.list_external_scenes_for_bridge(bridge.id)

      assert scene_id == scene.id

      Application.put_env(
        :hueworks,
        :web4_fake_ha_states,
        {:error, %{"code" => "unknown_error", "message" => "Unknown error"}}
      )

      html = view |> element("button[phx-click='sync_external_scenes']") |> render_click()
      [after_failed_read] = ExternalScenes.list_external_scenes_for_bridge(bridge.id)

      assert %{
               page_says_synced: html =~ "Home Assistant scenes synced.",
               mapped_scene_enabled: after_failed_read.enabled
             } == %{page_says_synced: false, mapped_scene_enabled: true}
    end
  end

  describe "Home Assistant MQTT export settings (IntegrationsConfigLive)" do
    # The export process is not running in the test environment, so nothing connects anywhere.
    test "a broker address pasted as a URL or with a port is refused or reduced to its host",
         %{conn: conn} do
      Repo.delete_all(AppSetting)

      Repo.insert!(%AppSetting{
        scope: "global",
        latitude: 40.7128,
        longitude: -74.006,
        timezone: "America/New_York"
      })

      # Control: a bare host name saves as typed.
      assert {html, "broker.test"} = save_export_host(conn, "broker.test")
      assert html =~ "Home Assistant MQTT export settings saved."

      accepted_as_typed =
        for pasted <- [
              "mqtt://broker.test:1883",
              "broker.test:1883",
              "broker.test/",
              "broker test"
            ],
            {html, stored} = save_export_host(conn, pasted),
            not (html =~ "hw-flash-bar-error"),
            stored != "broker.test" do
          stored
        end

      assert accepted_as_typed == [],
             "saved as the broker host with no error: " <> inspect(accepted_as_typed)
    end
  end

  describe "BH-WEB4-8: the Home Assistant panel shows whether the export is connected" do
    # Stand-ins for Tortoise, as the export's own tests use: nothing leaves the machine.
    defmodule ExportTortoiseStub do
      def publish(_client_id, _topic, _payload, _opts), do: :ok
    end

    defmodule ExportIdleClients do
      def start_child(_opts), do: {:ok, spawn(fn -> Process.sleep(:infinity) end)}

      def terminate_child(_supervisor, pid) when is_pid(pid) do
        Process.exit(pid, :kill)
        :ok
      end
    end

    setup do
      env = [
        ha_export_tortoise_module: ExportTortoiseStub,
        ha_export_tortoise_supervisor_module: ExportIdleClients,
        ha_export_dynamic_supervisor_module: ExportIdleClients,
        ha_export_tortoise_supervisor_name: ExportIdleClients
      ]

      originals = Map.new(env, fn {key, _value} -> {key, Application.get_env(:hueworks, key)} end)
      for {key, value} <- env, do: Application.put_env(:hueworks, key, value)
      on_exit(fn -> for {key, value} <- originals, do: restore_app_env(:hueworks, key, value) end)

      Repo.delete_all(AppSetting)

      {:ok, _settings} =
        AppSettings.upsert_global(%{
          latitude: 40.7128,
          longitude: -74.006,
          timezone: "America/New_York",
          ha_export_mqtt_host: "mqtt.invalid",
          ha_export_discovery_prefix: "homeassistant",
          ha_export_scenes_enabled: true
        })

      start_supervised!({Hueworks.HomeAssistant.Export, []})
      :ok
    end

    # Ian, 2026-11-29: the badge shows the real connection state, and "Republish" does not
    # claim to have published when it could not.
    test "an export with no broker connection is shown as not connected", %{conn: conn} do
      export = Hueworks.HomeAssistant.Export
      panel = "#home-assistant-integration"
      republish = "button[phx-click='republish_ha_export_entities']"
      republished = "Republished exported Home Assistant entities."

      # The export is enabled and running, and the broker has not accepted a connection.
      {:ok, view, _html} = live(conn, "/config/integrations")
      assert has_element?(view, "#{panel} .hw-status-badge", "Not connected")
      refute view |> element(republish) |> render_click() =~ republished

      # Control: once the broker accepts the connection, the same page reports it.
      Hueworks.ExportHarness.report_connected(export)
      :sys.get_state(export)

      {:ok, view, _html} = live(conn, "/config/integrations")
      assert has_element?(view, "#{panel} .hw-status-badge", "Connected")
      refute has_element?(view, "#{panel} .hw-status-badge", "Not connected")
      assert view |> element(republish) |> render_click() =~ republished
    end
  end

  describe "BH-HK-8: the HomeKit panel warns above 150 accessories" do
    # Ian, 2026-11-29: warn, and drop nothing. That a HomeKit bridge may carry at most 150
    # accessories is from memory of the HomeKit specification; what Apple Home does past
    # that number was not checked. The bridge is itself one of the accessories it publishes,
    # so 149 exported lights make 150, and the conservative reading counts it.
    test "150 accessories show no warning and 151 do", %{conn: conn} do
      area = Repo.insert!(%Area{name: "Big House"})

      bridge =
        insert_bridge!(%{
          type: :hue,
          name: "Hue",
          host: "192.0.2.80",
          credentials: %{"api_key" => "synthetic"}
        })

      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

      insert_exported = fn range ->
        rows =
          for index <- range do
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

        Repo.insert_all(Hueworks.Schemas.Light, rows)
      end

      warned? = fn ->
        {:ok, view, _html} = live(conn, "/config/integrations")
        has_element?(view, "#homekit-integration", "150 accessories")
      end

      # Control: at the limit, the bridge and 149 lights, there is no warning.
      insert_exported.(1..149)
      assert {:ok, server, _topology} = Hueworks.HomeKit.AccessoryGraph.build()
      assert length(server.accessories) == 150
      refute warned?.()

      insert_exported.(150..150)
      assert warned?.()
    end
  end

  describe "General settings (GeneralConfigLive)" do
    # "Use my location" sends the browser's own timezone name along with the coordinates.
    # Browsers report "Etc/Unknown" when they cannot map the system zone, and a browser newer
    # than the bundled tz database can report a zone it does not have yet.
    test "a browser-reported timezone the app cannot use is not saved as the timezone", %{
      conn: conn
    } do
      # Control: a known zone from the browser is saved and usable.
      assert {:error, {:live_redirect, %{to: "/config"}}} =
               locate_and_save(conn, "America/Chicago")

      assert AppSettings.get_global().timezone == "America/Chicago"
      assert {:ok, _now} = DateTime.now("America/Chicago")

      locate_and_save(conn, "Etc/Unknown")
      timezone = AppSettings.get_global().timezone

      assert is_nil(timezone) or match?({:ok, _now}, DateTime.now(timezone)),
             "saved timezone #{inspect(timezone)}: DateTime.now/1 answers " <>
               inspect(DateTime.now(timezone)) <>
               " and Circadian.local_today/1 answers " <>
               inspect(Hueworks.Circadian.local_today(AppSettings.solar_config()))
    end

    # Ian, 2026-11-29: a fresh install preselects the browser's timezone. Until the browser
    # has reported one, nothing is preselected, and a save without a choice is refused.
    test "a fresh install never saves a UTC timezone that nobody chose", %{conn: conn} do
      Repo.delete_all(AppSetting)
      {:ok, view, _html} = live(conn, "/config/general")

      selected? = fn zone ->
        has_element?(view, "#global_timezone option[selected][value='#{zone}']")
      end

      coordinates = %{"latitude" => "41.8781", "longitude" => "-87.6298"}

      # Before the browser has said where it is, UTC is not preselected.
      refute selected?.("Etc/UTC")

      # Saving coordinates with no timezone chosen is refused, and nothing is stored.
      render_submit(view, "save_global_solar", Map.put(coordinates, "timezone", ""))
      assert Repo.aggregate(AppSetting, :count) == 0

      # The browser reports its zone, and the page preselects it.
      render_hook(view, "browser_timezone", %{"timezone" => "America/Chicago"})
      assert selected?.("America/Chicago")

      assert {:error, {:live_redirect, %{to: "/config"}}} =
               render_submit(
                 view,
                 "save_global_solar",
                 Map.put(coordinates, "timezone", "America/Chicago")
               )

      assert AppSettings.get_global().timezone == "America/Chicago"
    end

    # An integration save can create the settings row before any location exists
    # (BH-CFG-7). That row carries the default timezone, and nobody chose it either.
    test "settings saved without a location still leave the timezone unselected", %{conn: conn} do
      Repo.delete_all(AppSetting)

      Repo.insert!(%AppSetting{
        scope: "global",
        timezone: "Etc/UTC",
        homekit_bridge_name: "Den Bridge"
      })

      {:ok, view, _html} = live(conn, "/config/general")

      # Control: the row is the one the page loaded.
      assert AppSettings.get_global().homekit_bridge_name == "Den Bridge"

      refute has_element?(view, "#global_timezone option[selected][value='Etc/UTC']")
    end
  end

  # -- fixtures --------------------------------------------------------------------------

  defp pico_world(opts \\ []) do
    unique = System.unique_integer([:positive])
    area = Repo.insert!(%Area{name: "Kitchen #{unique}"})
    other_area = Repo.insert!(%Area{name: "Dining #{unique}"})

    bridge =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta #{unique}",
        host: "10.0.0.#{rem(unique, 200) + 20}",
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

    _other_light =
      Repo.insert!(%Light{
        name: "Dining Pendant",
        source: :caseta,
        source_id: "44",
        bridge_id: bridge.id,
        area_id: other_area.id,
        enabled: true
      })

    devices =
      [{"device-1", "Kitchen Pico", "1"}] ++
        if(opts[:second_pico?], do: [{"device-2", "Kitchen Door Pico", "2"}], else: [])

    raw = %{
      lights: [%{zone_id: "42", area_id: "100", name: "Kitchen / Cans"}],
      pico_buttons:
        for {device_id, name, prefix} <- devices, number <- 2..6 do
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
    pico = Enum.find(picos, &(&1.source_id == "device-1"))
    second_pico = Enum.find(picos, &(&1.source_id == "device-2"))

    # The sync auto-detected the Area from the Caseta light in the same Lutron area.
    ^area = Repo.get!(Area, pico.area_id)

    %{
      bridge: bridge,
      area: area,
      other_area: other_area,
      light: light,
      pico: pico,
      second_pico: second_pico
    }
  end

  # Creates a control group holding `light` and binds the Pico's first button to it, through
  # the page.
  defp configure_pico(view, pico, light) do
    view |> element("button[phx-click='create_control_group']") |> render_click()
    [%{"id" => group_id}] = stored_control_groups(pico)

    render_change(view, "select_control_group_entity", %{
      "entity" => "light",
      "id" => Integer.to_string(light.id)
    })

    view
    |> form("#pico-binding-editor-form", %{"action" => "on", "target_ids" => [group_id]})
    |> render_change()

    button = hd(pico.buttons)

    view
    |> element("button[phx-click='assign_button_manually'][phx-value-id='#{button.id}']")
    |> render_click()

    %{group_id: group_id, button: button}
  end

  defp save_export_host(conn, host) do
    {:ok, view, _html} = live(conn, "/config/integrations")

    html =
      view
      |> form("form[phx-submit='save_ha_export']", %{
        "ha_export_scenes_enabled" => "true",
        "ha_export_mqtt_host" => host,
        "ha_export_mqtt_port" => "1883"
      })
      |> render_submit()

    {html, AppSettings.get_global().ha_export_mqtt_host}
  end

  defp locate_and_save(conn, timezone) do
    Repo.delete_all(AppSetting)
    {:ok, view, _html} = live(conn, "/config/general")

    html =
      view
      |> element("#locate-btn")
      |> render_hook("geolocation_success", %{
        "latitude" => 41.8781,
        "longitude" => -87.6298,
        "timezone" => timezone
      })

    assert html =~ "Location and timezone received from browser."

    view |> form("form[phx-submit='save_global_solar']") |> render_submit()
  end

  defp stored_control_groups(pico), do: pico.id |> Picos.get_device() |> Picos.control_groups()

  defp bound_group_ids(button) do
    case PicoButton.action_config_struct(Repo.get!(PicoButton, button.id)) do
      %{target_kind: :control_groups, target_ids: target_ids} -> target_ids
      _other -> []
    end
  end

  defp press(pico, button) do
    Phoenix.PubSub.broadcast(
      Hueworks.PubSub,
      Picos.topic(),
      {:pico_button_press, pico.id, button.source_id}
    )
  end

  defp crash_summary({{%{__struct__: struct} = error, _stack}, _call}),
    do: {struct, Exception.message(error) |> String.slice(0, 120)}

  defp crash_summary({{reason, _stack}, _call}), do: reason
  defp crash_summary(reason), do: reason

  defp run_unlinked(fun) do
    parent = self()
    {pid, monitor} = spawn_monitor(fn -> send(parent, {:returned, self(), fun.()}) end)

    receive do
      {:returned, ^pid, value} ->
        Process.demonitor(monitor, [:flush])
        {:returned, value}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:caller_killed, reason}
    after
      5_000 -> :timeout
    end
  end
end
