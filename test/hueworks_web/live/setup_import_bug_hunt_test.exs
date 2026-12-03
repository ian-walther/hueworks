defmodule HueworksWeb.SetupImportBugHuntTest do
  @moduledoc """
  Bug-hunt tests for the setup, onboarding, and import LiveViews (chunk WEB-3).

  Every test here is tagged `:bug_hunt` and excluded from the default run. Run with:

      mix test test/hueworks_web/live/setup_import_bug_hunt_test.exs --only bug_hunt
  """

  use HueworksWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Hueworks.{Areas, Bridges, Credentials, Onboarding, Repo}
  alias Hueworks.Import.Normalize
  alias Hueworks.Schemas.{AppSetting, Area, Bridge, BridgeImport, Group, Light}

  @env_keys [
    :import_pipeline,
    :import_pipeline_payload,
    :onboarding_import_pipeline,
    :connection_test_modules,
    :credentials_root,
    :web3_bug_hunt_test_pid
  ]

  setup do
    previous = Map.new(@env_keys, &{&1, Application.get_env(:hueworks, &1)})

    credentials_root =
      Path.join(System.tmp_dir!(), "hueworks_web3_hunt_#{System.unique_integer([:positive])}")

    Application.put_env(:hueworks, :credentials_root, credentials_root)
    Application.put_env(:hueworks, :import_pipeline, __MODULE__.PayloadPipeline)
    Application.put_env(:hueworks, :web3_bug_hunt_test_pid, self())

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> restore_app_env(:hueworks, key, value) end)
      File.rm_rf(credentials_root)
    end)

    :ok
  end

  describe "reimport review (BridgeReimportLive)" do
    # A Zigbee2MQTT group's metadata is built by the real normalizer from a synthetic bridge
    # payload. The names are Russian for "Bedroom" and "Bedroom lamp 1/2". After the initial
    # import the user adds a scene to the group in Zigbee2MQTT, so the next reimport lists a
    # "Bridge metadata" automatic update for the group.
    test "the reimport review is valid UTF-8 when bridge metadata holds multi-byte names", %{
      conn: conn
    } do
      bridge =
        insert_bridge!(%{
          type: :z2m,
          name: "Zigbee2MQTT",
          host: "10.0.0.241",
          credentials: %{"broker_port" => 1883, "base_topic" => "zigbee2mqtt"},
          import_complete: false,
          enabled: true
        })

      put_payload(Normalize.normalize(bridge, z2m_raw(scenes: [])))

      {:ok, import_view, _html} = live(conn, "/config/bridges/#{bridge.id}/import")
      render(import_view)
      import_view |> element("button[phx-click='apply_materialization']") |> render_click()

      # Control: the initial import created the two lights and the group.
      assert Repo.aggregate(Light, :count) == 2
      assert %Group{name: "Спальня"} = Repo.get_by!(Group, bridge_id: bridge.id)

      put_payload(Normalize.normalize(bridge, z2m_raw(scenes: [%{"id" => 1, "name" => "Вечер"}])))

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/reimport")
      html = render(view)

      # Control: the review is ready and lists the metadata change.
      assert get_assign(view, :import_status) == :ready
      assert html =~ "Bridge metadata"

      metadata_values =
        for area <- get_assign(view, :review).existing,
            item <- area.automatic_updates,
            change <- item.changes,
            change.field == :metadata,
            value <- [change.current, change.bridge],
            do: HueworksWeb.BridgeReimportLive.format_review_value(value)

      assert metadata_values != []

      # The page as the server renders it. A LiveView diff is pushed through
      # Phoenix.Socket.V2.JSONSerializer, i.e. Jason, inside the LiveView process
      # (Phoenix.Channel.Server.push/6), and Jason raises on a binary that is not UTF-8.
      rendered =
        view
        |> socket_assigns()
        |> HueworksWeb.BridgeReimportLive.render()
        |> Phoenix.HTML.Safe.to_iodata()
        |> IO.iodata_to_binary()

      assert String.valid?(rendered),
             "the rendered review is not valid UTF-8; cut values: " <>
               inspect(Enum.reject(metadata_values, &String.valid?/1), binaries: :as_binaries)

      assert {:ok, _json} = Jason.encode(rendered)
      assert Enum.all?(metadata_values, &String.valid?/1)
    end

    test "applying a reimport whose destination Area was deleted shows an error and keeps the page",
         %{conn: conn} do
      bridge = insert_imported_hue_bridge!("10.0.0.242")
      insert_hue_light!(bridge, "light-1", "Existing lamp")
      area = Repo.insert!(%Area{name: "Den"})

      put_payload(%{
        areas: [],
        lights: [hue_light("light-1", "Existing lamp"), hue_light("light-2", "New lamp")],
        groups: [],
        memberships: %{}
      })

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/reimport")
      render(view)

      render_change(view, "set_entity_resolution", %{
        "type" => "lights",
        "source_id" => "light-2",
        "resolution" => "import"
      })

      html =
        render_change(view, "set_entity_area", %{
          "type" => "lights",
          "source_id" => "light-2",
          "target_area_id" => Integer.to_string(area.id)
        })

      # Control: the review is about to import one light into the Area.
      assert get_assign(view, :review).transaction.import == 1
      assert html =~ "Apply Bridge Changes"

      # The Area is deleted from the Areas page in another tab.
      assert {:ok, _area} = Areas.delete_area(area)

      result = click_and_catch(view, "#apply-reimport")

      assert {:ok, html} = result
      assert Process.alive?(view.pid)
      assert get_assign(view, :import_status) == :error
      assert html =~ "out of date"
      assert Repo.get_by(Light, bridge_id: bridge.id, source_id: "light-2") == nil
    end

    test "a reimport review opened before \"Delete entities\" does not re-create the deleted entities",
         %{conn: conn} do
      bridge = insert_imported_hue_bridge!("10.0.0.243")
      insert_hue_light!(bridge, "light-1", "Existing lamp")

      put_payload(%{
        areas: [],
        lights: [hue_light("light-1", "Existing lamp")],
        groups: [],
        memberships: %{}
      })

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/reimport")
      html = render(view)

      # Control: the review shows one existing entity and nothing to import.
      review = get_assign(view, :review)
      assert review.summary.existing == 1
      assert review.summary.new == 0
      assert review.transaction.import == 0
      assert html =~ "Apply Safe Refresh"

      # "Delete entities" on the Bridges page in another tab.
      assert {:ok, _result} = Bridges.delete_entities(Repo.get!(Bridge, bridge.id))
      assert Repo.aggregate(Light, :count) == 0

      result = click_and_catch(view, "#apply-reimport")
      assert {:ok, _html} = result

      # "Apply Safe Refresh" promised to import nothing.
      assert Repo.aggregate(Light, :count) == 0
    end
  end

  describe "guided setup (SetupLive)" do
    setup do
      Repo.delete_all(AppSetting)
      :ok
    end

    test "an inventory refresh that finishes after its bridge was deleted leaves the setup page running",
         %{conn: conn} do
      Application.put_env(:hueworks, :onboarding_import_pipeline, __MODULE__.BlockingPipeline)
      assert {:ok, _settings} = Onboarding.choose_path(:ha_assisted)
      bridge = insert_ha_bridge!()
      bridge_id = bridge.id

      {:ok, view, _html} = live(conn, "/setup")

      view
      |> element("button[phx-click='refresh_ha_inventory'][phx-value-bridge_id='#{bridge.id}']")
      |> render_click()

      assert_receive {:inventory_refresh_started, ^bridge_id, task_pid}

      # Control: the page shows the refresh in progress.
      assert render(view) =~ "Refreshing..."

      # The bridge is deleted from the Bridges page in another tab.
      assert {:ok, _bridge} = Bridges.delete_bridge(bridge)

      Process.flag(:trap_exit, true)
      send(task_pid, :finish_inventory_refresh)

      result =
        try do
          {:ok, render_async(view)}
        catch
          :exit, reason -> {:exit, reason}
        end

      assert {:ok, html} = result
      refute html =~ "Refreshing..."
    end

    test "the optional exports step is labelled Optional", %{conn: conn} do
      assert {:ok, _settings} = Onboarding.choose_path(:ha_assisted)

      {:ok, view, _html} = live(conn, "/setup")

      # Control: the step exists.
      assert has_element?(view, "#setup-exports", "Configure optional exports")
      assert has_element?(view, "#setup-exports p", "Optional")
    end

    # Ian, 2026-11-29. Saving a Home Assistant bridge lands on /setup with a marker that
    # starts the inventory fetch. If the marker stays in the address, Back from the Area
    # design page returns to it, fetches again, and forwards again. The page takes the marker
    # out of its own address when the fetch starts.
    test "the fetch marker is dropped from the address when the fetch starts", %{conn: conn} do
      Application.put_env(:hueworks, :onboarding_import_pipeline, __MODULE__.InventoryPipeline)
      assert {:ok, _settings} = Onboarding.choose_path(:ha_assisted)
      bridge = insert_ha_bridge!()

      # A patch issued while the page mounts is not reported to the test as a patch, so the
      # test watches for the page handling its own address again, without the marker.
      test_pid = self()
      handler = "web3-bug-hunt-setup-params-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:phoenix, :live_view, :handle_params, :start],
        fn _event, _measurements, metadata, _config ->
          if metadata.socket.view == HueworksWeb.SetupLive do
            send(test_pid, {:setup_address, URI.parse(metadata.uri).query, metadata.params})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, view, _html} = live(conn, "/setup?refresh_ha_inventory=#{bridge.id}")

      # Control: the inventory is fetched once and the page forwards to Area design.
      assert_redirect(view, "/setup/areas", 1_000)
      assert Repo.aggregate(BridgeImport, :count) == 1

      assert_received {:setup_address, nil, params} when map_size(params) == 0
    end
  end

  describe "bridge form (BridgeLive), Caseta credentials" do
    test "a rejected Caseta save leaves no credential files behind", %{conn: conn} do
      Application.put_env(:hueworks, :connection_test_modules, %{
        caseta: __MODULE__.RecordingCaseta
      })

      # The bridge is already configured under its old address.
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta Bridge",
        host: "192.168.1.50",
        external_id: "047a00fc",
        credentials: %{
          "cert_path" => "/nonexistent/old_cert.crt",
          "key_path" => "/nonexistent/old_key.key",
          "cacert_path" => "/nonexistent/old_cacert.crt"
        },
        import_complete: true,
        enabled: true
      })

      {:ok, view, _html} =
        live(conn, "/config/bridges/new?type=caseta&external_id=047a00fc&host=192.168.1.77")

      upload_caseta_files(view, [:caseta_cert, :caseta_key, :caseta_cacert])
      render_click(view, "test_bridge", %{})
      assert render_async(view) =~ "Connection verified."

      html = render_click(view, "proceed_bridge", %{})

      # Control: the save was rejected and no second bridge exists.
      assert Repo.aggregate(Bridge, :count) == 1
      assert html =~ "already exists" or html =~ "already been taken"

      assert Path.wildcard(Path.join(Credentials.caseta_dir(), "192.168.1.77_*")) == []
    end

    test "replacing one Caseta file after a failed test keeps the other two", %{conn: conn} do
      Application.put_env(:hueworks, :connection_test_modules, %{
        caseta: __MODULE__.RejectingCaseta
      })

      {:ok, view, _html} = live(conn, "/config/bridges/new?type=caseta&host=192.168.1.78")

      upload_caseta_files(view, [:caseta_cert, :caseta_key, :caseta_cacert])
      render_click(view, "test_bridge", %{})

      # Control: the first test ran against three staged files and was rejected by the bridge.
      assert_receive {:caseta_test, first_staged, [true, true, true]}
      assert map_size(first_staged) == 3
      assert render_async(view) =~ "certificate was rejected"

      # The user swaps in a different certificate and tests again.
      upload_caseta_files(view, [:caseta_cert])
      html = render_click(view, "test_bridge", %{})

      refute html =~ "Missing required files"
      assert_receive {:caseta_test, _second_staged, [true, true, true]}
    end
  end

  describe "BH-WEB3-10: an import that found nothing says so (BridgeSetupLive)" do
    # Ian, 2026-11-29: the review says the bridge reported nothing and does not offer to
    # apply, and the bridge stays un-imported so the import can be tried again.
    test "an empty import is not offered for applying", %{conn: conn} do
      bridge =
        insert_bridge!(%{
          type: :z2m,
          name: "Zigbee2MQTT",
          host: "10.0.0.242",
          credentials: %{"broker_port" => 1883, "base_topic" => "zigbee2mqtt"},
          import_complete: false,
          enabled: true
        })

      put_payload(
        Normalize.normalize(bridge, %{
          "broker_host" => "mqtt.invalid",
          "devices" => [],
          "groups" => []
        })
      )

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/import")
      html = render(view)

      # Control: the import ran and the page is past its loading state.
      assert get_assign(view, :import_status) == :ready
      assert get_assign(view, :normalized).lights == []

      refute has_element?(view, "button[phx-click='apply_materialization']")
      assert html =~ ~r/reported no lights/i
      assert Repo.get!(Hueworks.Schemas.Bridge, bridge.id).import_complete == false
    end

    # A room with no lights is not something to import either: under BH-IMPI-7 it creates
    # nothing, so applying would again report a completed import of nothing.
    test "an import with rooms and no lights is not offered for applying", %{conn: conn} do
      bridge =
        insert_bridge!(%{
          type: :hue,
          name: "Hue Bridge",
          host: "10.0.0.243",
          credentials: %{"api_key" => "key"},
          import_complete: false,
          enabled: true
        })

      put_payload(
        Normalize.normalize(bridge, %{
          "lights" => %{},
          "groups" => %{"1" => %{"name" => "Den", "type" => "Room", "lights" => []}}
        })
      )

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/import")
      html = render(view)

      # Control: the import ran, and it holds the room and no lights.
      assert get_assign(view, :import_status) == :ready
      assert [%{name: "Den"}] = get_assign(view, :normalized).areas
      assert get_assign(view, :normalized).lights == []

      refute has_element?(view, "button[phx-click='apply_materialization']")
      assert html =~ ~r/reported no lights/i
    end
  end

  describe "import page against the real pipeline (BridgeSetupLive)" do
    setup do
      Application.put_env(:hueworks, :import_pipeline, Hueworks.Import.Pipeline)
      :ok
    end

    # The bridge address is loopback, where nothing listens on the LEAP port (8081), so the
    # connection is refused: CasetaLeap.connect/2 returns {:error, :econnrefused}. A bridge
    # that is switched off or has a new address fails on the same line with :timeout or
    # :ehostunreach. Nothing beyond localhost is contacted.
    test "a Caseta bridge that cannot be reached is reported in plain language", %{conn: conn} do
      bridge =
        insert_bridge!(%{
          type: :caseta,
          name: "Caseta Bridge",
          host: "127.0.0.1",
          credentials: %{
            "cert_path" => "/nonexistent/hueworks-hunt/cert.crt",
            "key_path" => "/nonexistent/hueworks-hunt/key.key",
            "cacert_path" => "/nonexistent/hueworks-hunt/cacert.crt"
          },
          import_complete: false,
          enabled: true
        })

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/import")
      html = render(view)

      # Control: the page is in its error state and offers a retry.
      assert get_assign(view, :import_status) == :error
      assert html =~ "Could not load the bridge"
      assert has_element?(view, "button[phx-click='import_configuration']", "Try again")

      refute html =~ "no match of right hand side"
      refute get_assign(view, :import_error) =~ "{:error"
    end

    # A loopback websocket server stands in for Home Assistant. It answers the auth handshake
    # and every registry request with an empty result, then its connection process is killed,
    # which closes the TCP socket without a close frame (Home Assistant host lost, container
    # killed, connection reset).
    test "an open import review survives Home Assistant dropping the import connection", %{
      conn: conn
    } do
      server =
        start_supervised!(
          {Bandit,
           plug: {__MODULE__.FakeHomeAssistant, test_pid: self()},
           ip: :loopback,
           port: 0,
           startup_log: false}
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)

      bridge =
        insert_bridge!(%{
          type: :ha,
          name: "Home Assistant",
          host: "127.0.0.1:#{port}",
          credentials: %{"token" => "synthetic-token"},
          import_complete: false,
          enabled: true
        })

      {:ok, view, _html} = live(conn, "/config/bridges/#{bridge.id}/import")
      html = render(view)

      # Control: the import was fetched over the websocket and the review is ready.
      assert_receive {:fake_ha_connected, server_connection}
      assert get_assign(view, :import_status) == :ready
      assert html =~ "Apply Initial Import"

      {:links, links} = Process.info(view.pid, :links)
      import_clients = Enum.filter(links, &websockex_process?/1)

      Process.flag(:trap_exit, true)
      client_refs = Enum.map(import_clients, &Process.monitor/1)
      Process.exit(server_connection, :kill)

      # Wait until every import client still attached to the page has seen the drop.
      Enum.each(client_refs, fn ref -> assert_receive {:DOWN, ^ref, :process, _pid, _reason} end)

      result =
        try do
          {:ok, render(view)}
        catch
          :exit, reason -> {:exit, reason}
        end

      assert {:ok, html} = result
      assert html =~ "Apply Initial Import"
      assert Process.alive?(view.pid)
    end
  end

  # -- helpers ------------------------------------------------------------------------------

  defp websockex_process?(pid) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        match?({WebSockex, _function, _arity}, Keyword.get(dictionary, :"$initial_call"))

      nil ->
        false
    end
  end

  defp websockex_process?(_port), do: false

  defp put_payload(normalized),
    do: Application.put_env(:hueworks, :import_pipeline_payload, normalized)

  defp socket_assigns(view) do
    %{socket: %Phoenix.LiveView.Socket{assigns: assigns}} = :sys.get_state(view.pid)
    assigns
  end

  defp get_assign(view, key), do: view |> socket_assigns() |> Map.get(key)

  defp click_and_catch(view, selector) do
    Process.flag(:trap_exit, true)

    try do
      {:ok, view |> element(selector) |> render_click()}
    catch
      :exit, reason -> {:exit, reason}
    end
  end

  defp insert_ha_bridge! do
    insert_bridge!(%{
      type: :ha,
      name: "Home Assistant",
      host: "ha.home:8123",
      credentials: %{"token" => "token"}
    })
  end

  defp insert_imported_hue_bridge!(host) do
    insert_bridge!(%{
      type: :hue,
      name: "Hue Bridge",
      host: host,
      credentials: %{"api_key" => "key"},
      import_complete: true,
      enabled: true
    })
  end

  defp insert_hue_light!(bridge, source_id, name) do
    %Light{}
    |> Light.changeset(%{
      name: name,
      source: :hue,
      source_id: source_id,
      bridge_id: bridge.id,
      metadata: %{},
      normalized_json: %{
        "source" => "hue",
        "source_id" => source_id,
        "name" => name,
        "capabilities" => %{}
      }
    })
    |> Repo.insert!()
  end

  defp hue_light(source_id, name) do
    %{
      source: :hue,
      source_id: source_id,
      name: name,
      area_source_id: nil,
      capabilities: %{},
      identifiers: %{},
      metadata: %{}
    }
  end

  defp z2m_raw(scenes: scenes) do
    devices = [
      z2m_device("Спальня лампа 1", "0x00124b0000000001"),
      z2m_device("Спальня лампа 2", "0x00124b0000000002")
    ]

    %{
      "devices" => devices,
      "groups" => [
        %{
          "id" => 1,
          "friendly_name" => "Спальня",
          "members" =>
            Enum.map(devices, &%{"ieee_address" => &1["ieee_address"], "endpoint" => 1}),
          "scenes" => scenes
        }
      ]
    }
  end

  defp z2m_device(friendly_name, ieee) do
    %{
      "ieee_address" => ieee,
      "friendly_name" => friendly_name,
      "type" => "Router",
      "definition" => %{
        "model" => "LED1545G12",
        "vendor" => "IKEA",
        "description" => "TRADFRI bulb E27 WS opal 980lm",
        "exposes" => [
          %{"type" => "light", "features" => [%{"name" => "state"}, %{"name" => "brightness"}]}
        ]
      }
    }
  end

  defp upload_caseta_files(view, upload_names) do
    filenames = %{
      caseta_cert: "bridge.crt",
      caseta_key: "bridge.key",
      caseta_cacert: "bridge-ca.crt"
    }

    Enum.each(upload_names, fn upload_name ->
      filename = Map.fetch!(filenames, upload_name)

      upload =
        file_input(view, "form[phx-change='update_bridge']", upload_name, [
          %{
            last_modified: 1_700_000_000_000,
            name: filename,
            content: "synthetic test credential",
            type: "application/octet-stream"
          }
        ])

      render_upload(upload, filename)
    end)
  end

  # -- stubs --------------------------------------------------------------------------------

  defmodule PayloadPipeline do
    @moduledoc false
    alias Hueworks.Import.Plan
    alias Hueworks.Repo
    alias Hueworks.Schemas.BridgeImport

    def create_import(bridge) do
      normalized = Application.get_env(:hueworks, :import_pipeline_payload)

      if is_map(normalized) do
        %BridgeImport{}
        |> BridgeImport.changeset(%{
          bridge_id: bridge.id,
          raw_blob: %{},
          normalized_blob: normalized,
          review_blob: Plan.build_default(normalized),
          status: :normalized,
          imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.insert()
      else
        {:error, "Missing test import payload"}
      end
    end
  end

  defmodule BlockingPipeline do
    @moduledoc false
    alias Hueworks.Schemas.BridgeImport

    def create_import(bridge) do
      send(
        Application.fetch_env!(:hueworks, :web3_bug_hunt_test_pid),
        {:inventory_refresh_started, bridge.id, self()}
      )

      receive do
        :finish_inventory_refresh -> {:ok, %BridgeImport{bridge_id: bridge.id}}
      after
        5_000 -> {:error, :timeout}
      end
    end
  end

  defmodule InventoryPipeline do
    @moduledoc false
    alias Hueworks.Repo
    alias Hueworks.Schemas.BridgeImport

    def create_import(bridge) do
      {:ok,
       Repo.insert!(%BridgeImport{
         bridge_id: bridge.id,
         raw_blob: %{"floors" => [], "areas" => [], "config_entries" => []},
         normalized_blob: %{
           external_spaces: [%{kind: "ha_floor", external_id: "floor-1", name: "Floor One"}],
           areas: [],
           lights: [],
           groups: []
         },
         review_blob: %{},
         status: :normalized,
         imported_at: DateTime.utc_now() |> DateTime.truncate(:second)
       })}
    end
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

      def init(opts) do
        send(Keyword.fetch!(opts, :test_pid), {:fake_ha_connected, self()})
        {:push, {:text, ~s({"type":"auth_required"})}, opts}
      end

      def handle_in({text, [opcode: :text]}, state) do
        case Jason.decode!(text) do
          %{"type" => "auth"} ->
            {:push, {:text, ~s({"type":"auth_ok"})}, state}

          %{"id" => id} = request ->
            reply = %{
              "id" => id,
              "type" => "result",
              "success" => true,
              "result" => result(request["type"])
            }

            {:push, {:text, Jason.encode!(reply)}, state}
        end
      end

      # One light, so the review is offered for applying (BH-WEB3-10); every other request
      # gets an empty result.
      defp result("config/entity_registry/list") do
        [
          %{
            "entity_id" => "light.lamp",
            "platform" => "mqtt",
            "unique_id" => "lamp-1",
            "name" => "Lamp",
            "original_name" => "Lamp",
            "device_id" => nil,
            "area_id" => nil,
            "disabled_by" => nil
          }
        ]
      end

      defp result("get_states") do
        [
          %{
            "entity_id" => "light.lamp",
            "state" => "on",
            "attributes" => %{
              "friendly_name" => "Lamp",
              "supported_color_modes" => ["brightness"]
            }
          }
        ]
      end

      defp result(_type), do: []

      def handle_info(_message, state), do: {:ok, state}
      def terminate(_reason, _state), do: :ok
    end
  end

  defmodule RecordingCaseta do
    @moduledoc false
    def test(_host, _staged), do: {:ok, "Caseta Bridge"}
  end

  defmodule RejectingCaseta do
    @moduledoc false
    def test(_host, staged) do
      exists =
        Enum.map([:caseta_cert, :caseta_key, :caseta_cacert], fn key ->
          staged |> Map.get(key) |> to_string() |> File.exists?()
        end)

      send(
        Application.fetch_env!(:hueworks, :web3_bug_hunt_test_pid),
        {:caseta_test, staged, exists}
      )

      {:error, "Caseta test failed: the certificate was rejected by the bridge."}
    end
  end
end
