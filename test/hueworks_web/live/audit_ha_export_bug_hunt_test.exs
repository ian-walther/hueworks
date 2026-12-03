defmodule HueworksWeb.AuditHaExportBugHuntTest do
  @moduledoc """
  Open findings from the audit of the Home Assistant MQTT export fixes that need a LiveView:
  the export's connection badge on the Integrations page after a save (BH-WEB4-11). See
  `planning/bug-hunt/01-findings.md`.

  Every test here is tagged `:bug_hunt` and excluded from the default run. Run with:

      mix test test/hueworks_web/live/audit_ha_export_bug_hunt_test.exs --only bug_hunt

  Nothing here reaches a broker. The export's MQTT client is an idle process, and a client's
  connection is reported by calling the handler the export started it with, as Tortoise
  does when a broker accepts it.
  """

  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.AppSettings
  alias Hueworks.HomeAssistant.Export
  alias Hueworks.Repo
  alias Hueworks.Schemas.AppSetting

  @env_keys [
    :ha_export_tortoise_module,
    :ha_export_tortoise_supervisor_module,
    :ha_export_dynamic_supervisor_module,
    :ha_export_tortoise_supervisor_name,
    :ha_export_publish_sink
  ]

  @badge "#home-assistant-integration .hw-status-badge"
  @save_form "form[phx-submit='save_ha_export']"

  defmodule TortoiseStub do
    def publish(_client_id, _topic, _payload, _opts), do: :ok
  end

  # Stands in for Tortoise.Supervisor and for DynamicSupervisor.terminate_child/2, and tells
  # the test the options each client was started with.
  defmodule IdleClients do
    def start_child(opts) do
      send(Application.fetch_env!(:hueworks, :ha_export_publish_sink), {:client_started, opts})
      {:ok, spawn(fn -> Process.sleep(:infinity) end)}
    end

    def terminate_child(_supervisor, pid) when is_pid(pid) do
      Process.exit(pid, :kill)
      :ok
    end
  end

  setup do
    original_env = Map.new(@env_keys, &{&1, Application.get_env(:hueworks, &1)})
    Application.put_env(:hueworks, :ha_export_tortoise_module, TortoiseStub)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_module, IdleClients)
    Application.put_env(:hueworks, :ha_export_dynamic_supervisor_module, IdleClients)
    Application.put_env(:hueworks, :ha_export_tortoise_supervisor_name, IdleClients)
    Application.put_env(:hueworks, :ha_export_publish_sink, self())

    on_exit(fn ->
      Enum.each(original_env, fn {key, value} ->
        Hueworks.DataCase.restore_app_env(:hueworks, key, value)
      end)
    end)

    Repo.delete_all(AppSetting)

    {:ok, _settings} =
      AppSettings.upsert_global(%{
        latitude: 40.7128,
        longitude: -74.006,
        timezone: "America/New_York",
        ha_export_mqtt_host: "broker.test",
        ha_export_mqtt_port: 1883,
        ha_export_discovery_prefix: "homeassistant",
        ha_export_scenes_enabled: true
      })

    start_supervised!({Export, []})
    report_connected(handler_started_for_client())
    :ok
  end

  # -- BH-WEB4-11: the badge after a save -----------------------------------------------------

  # Ian, 2026-11-29 (BH-WEB4-8): the badge shows the real connection state. The page reads
  # `Export.runtime_status/0` at mount and straight after a save. A save that changes an
  # export setting makes the export stop its client and start a new one, so that read is
  # always "Not connected", and nothing tells the page when the new client connects.
  test "after a save that restarts the export's client, the badge shows Connected once it connects",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/config/integrations")
    assert badge_text(view) == "Connected"

    # Control: a save that changes nothing keeps the client, and the badge.
    save(view, %{"ha_export_area_selects_enabled" => "false"})
    refute_received {:client_started, _opts}
    assert badge_text(view) == "Connected"

    # A save that changes a setting starts a new client, which then connects.
    save(view, %{"ha_export_area_selects_enabled" => "true"})
    new_handler = handler_started_for_client()
    report_connected(new_handler)

    # Control: the export itself is connected again.
    assert Export.runtime_status() == :connected

    badge = wait_for_badge(view, "Connected")
    assert badge == "Connected", "the badge reads #{inspect(badge)} with the export connected"
  end

  # Closes a fix that re-reads the status once, a fixed time after the save. A broker can
  # take longer than any such delay to accept the new client.
  test "the badge shows Connected when the new client connects more than a second after the save",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/config/integrations")
    assert badge_text(view) == "Connected"

    save(view, %{"ha_export_area_selects_enabled" => "true"})
    new_handler = handler_started_for_client()

    Process.sleep(1_200)
    report_connected(new_handler)
    assert Export.runtime_status() == :connected

    badge = wait_for_badge(view, "Connected")
    assert badge == "Connected", "the badge reads #{inspect(badge)} with the export connected"
  end

  defp save(view, overrides) do
    params =
      Map.merge(
        %{
          "ha_export_scenes_enabled" => "true",
          "ha_export_area_selects_enabled" => "false",
          "ha_export_lights_enabled" => "false",
          "ha_export_mqtt_host" => "broker.test",
          "ha_export_mqtt_port" => "1883",
          "ha_export_mqtt_username" => "",
          "ha_export_mqtt_password" => "",
          "ha_export_discovery_prefix" => "homeassistant"
        },
        overrides
      )

    view |> form(@save_form, params) |> render_submit()
    :sys.get_state(Export)
  end

  # The `{module, args}` handler the export started its latest client with.
  defp handler_started_for_client do
    assert_receive {:client_started, opts}, 1_000
    Keyword.fetch!(opts, :handler)
  end

  # What that client's handler does when the broker accepts the connection.
  defp report_connected({module, args}) do
    {:ok, handler_state} = module.init(args)
    {:ok, _handler_state} = module.connection(:up, handler_state)
    :sys.get_state(Export)
    :ok
  end

  # The badge text once it reads `expected`, or what it reads after a second.
  defp wait_for_badge(view, expected, attempts \\ 50) do
    text = badge_text(view)

    if text == expected or attempts == 0 do
      text
    else
      Process.sleep(20)
      wait_for_badge(view, expected, attempts - 1)
    end
  end

  defp badge_text(view) do
    view
    |> element(@badge)
    |> render()
    |> String.replace(~r/<[^>]+>/, "")
    |> String.trim()
  end
end
