defmodule Hueworks.BridgeLifecycleBugHuntTest do
  @moduledoc """
  Failing reproductions for bridge-lifecycle candidates (IMP-A: external scenes, bridge
  delete and disable, seeds). Excluded from the default run; use `mix test --only bug_hunt`.

  Every seed file here is synthetic and lives in the system temp directory. Nothing in this
  file reads or writes a credential file.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.{ActiveScenes, BridgeSeeds, Bridges, ExternalScenes}
  alias Hueworks.Control.HueBridge
  alias Hueworks.Import.Pipeline
  alias Hueworks.Schemas.{Area, Bridge, BridgeImport, ExternalSceneMapping, Scene}
  alias Hueworks.Subscription.GenericEventStream
  alias Hueworks.Subscription.HomeAssistantEventStream.Connection, as: HAConnection

  # -- External scenes -------------------------------------------------------------------

  describe "BH-IMPB-1: a Home Assistant scene mapped to \"No mapping\" is ignored when it fires" do
    test "the stream connection survives a scene whose mapping was set back to No mapping" do
      area = Repo.insert!(%Area{name: "Kitchen"})
      bridge = ha_bridge!()
      scene = Repo.insert!(%Scene{name: "Cooking", area_id: area.id, metadata: %{}})

      {:ok, [external]} =
        ExternalScenes.sync_home_assistant_scenes(bridge, [
          %{"source_id" => "scene.cooking", "name" => "Cooking Trigger"}
        ])

      # Control: the page's form params map the scene, and the event activates it.
      assert {:ok, %ExternalSceneMapping{}} =
               ExternalScenes.update_mapping(external, %{
                 "external_scene_id" => Integer.to_string(external.id),
                 "scene_id" => Integer.to_string(scene.id),
                 "enabled" => "true"
               })

      state = ha_state(bridge)

      assert {:ok, ^state} =
               HAConnection.handle_frame({:text, scene_event("scene.cooking")}, state)

      assert ActiveScenes.get_for_area(area.id).scene_id == scene.id

      # The operator picks "No mapping" (`<option value="">`) and saves. The "Enabled"
      # checkbox stays checked, which is its default.
      assert {:ok, %ExternalSceneMapping{scene_id: nil, enabled: true}} =
               external.id
               |> ExternalScenes.get_external_scene()
               |> ExternalScenes.update_mapping(%{
                 "external_scene_id" => Integer.to_string(external.id),
                 "scene_id" => "",
                 "enabled" => "true"
               })

      result =
        try do
          HAConnection.handle_frame({:text, scene_event("scene.cooking")}, state)
        rescue
          error -> {:raised, error}
        end

      assert {:ok, ^state} = result
    end

    test "one unmapped scene in a service call does not stop the mapped scene beside it" do
      area = Repo.insert!(%Area{name: "Den"})
      bridge = ha_bridge!()
      scene = Repo.insert!(%Scene{name: "Movie", area_id: area.id, metadata: %{}})

      {:ok, externals} =
        ExternalScenes.sync_home_assistant_scenes(bridge, [
          %{"source_id" => "scene.a_unmapped", "name" => "A"},
          %{"source_id" => "scene.b_movie", "name" => "B"}
        ])

      unmapped = Enum.find(externals, &(&1.source_id == "scene.a_unmapped"))
      mapped = Enum.find(externals, &(&1.source_id == "scene.b_movie"))

      {:ok, _} = ExternalScenes.update_mapping(unmapped, %{"scene_id" => ""})
      {:ok, _} = ExternalScenes.update_mapping(mapped, %{"scene_id" => scene.id})

      # Control: the mapped scene alone activates.
      assert ["scene.b_movie"] =
               ExternalScenes.activate_home_assistant_scenes(bridge.id, ["scene.b_movie"])

      result =
        try do
          ExternalScenes.activate_home_assistant_scenes(bridge.id, [
            "scene.a_unmapped",
            "scene.b_movie"
          ])
        rescue
          error -> {:raised, error}
        end

      assert result == ["scene.b_movie"]
    end
  end

  # -- Bridge delete ---------------------------------------------------------------------

  defmodule FakeStreamConnection do
    @moduledoc false

    def start_link(bridge) do
      {:ok, pid} = Task.start_link(fn -> Process.sleep(:infinity) end)

      if listener = Process.whereis(:impb_stream_listener) do
        send(listener, {:stream_connection_started, bridge.id, pid})
      end

      {:ok, pid}
    end

    def refresh(pid, _bridge), do: {:ok, pid}
  end

  describe "BH-IMPB-2: deleting a bridge closes its event-stream connection" do
    test "the Hue stream manager stops the connection of a bridge that was deleted" do
      Process.register(self(), :impb_stream_listener)

      bridge =
        insert_bridge!(%{
          type: :hue,
          name: "Hue",
          host: "192.0.2.31",
          credentials: %{"api_key" => "synthetic"}
        })

      bridge_id = bridge.id

      # The application's own managers are running in the test environment, so this test
      # starts a separate manager with a fake connection module rather than let the real
      # one open a socket. A fix that tells managers through a broadcast reaches it; a
      # fix that addresses the four named managers directly must also be given this name.
      manager =
        start_supervised!(
          {GenericEventStream,
           name: :impb_delete_stream,
           bridge_type: :hue,
           connection_module: FakeStreamConnection,
           readiness_fun: fn -> true end,
           restart_delay_ms: 10}
        )

      assert_receive {:stream_connection_started, ^bridge_id, connection}
      monitor = Process.monitor(connection)

      # Control: the manager tracks exactly this connection for this bridge.
      assert %{connection_refs: refs} = :sys.get_state(manager)
      assert Map.keys(refs) == [connection]

      assert {:ok, _deleted} = Bridges.delete_bridge(bridge)
      assert Repo.get(Bridge, bridge_id) == nil

      assert_receive {:DOWN, ^monitor, :process, ^connection, _reason}, 500
      assert %{connection_refs: refs} = :sys.get_state(manager)
      assert refs == %{}
    end
  end

  # -- Seeds -----------------------------------------------------------------------------

  describe "BH-IMPB-3: a rejected bridge seed is reported without its credential values" do
    test "the release seed error does not print the broker password" do
      password = "synthetic-broker-password"

      path =
        seed_file!([
          %{
            "type" => "z2m",
            "name" => "Zigbee2MQTT",
            "host" => "192.0.2.40",
            # One digit too many: outside 1..65535, so the changeset rejects the bridge.
            "credentials" => %{
              "broker_port" => 188_300,
              "username" => "hueworks",
              "password" => password
            }
          }
        ])

      original = System.get_env("BRIDGE_SECRETS_PATH")
      System.put_env("BRIDGE_SECRETS_PATH", path)

      on_exit(fn ->
        if original,
          do: System.put_env("BRIDGE_SECRETS_PATH", original),
          else: System.delete_env("BRIDGE_SECRETS_PATH")
      end)

      error = assert_raise RuntimeError, fn -> Hueworks.Release.seed_bridges() end

      # Control: this is the seed failure, for the port, and nothing was created.
      assert error.message =~ "Bridge seed failed"
      assert error.message =~ "broker_port"
      assert Repo.aggregate(Bridge, :count) == 0

      refute error.message =~ password
    end
  end

  describe "BH-IMPB-4: a seed whose credential key is misspelled is rejected" do
    test "a Hue seed with \"apikey\" does not create a bridge that has no API key" do
      # Control: the correct key is stored.
      good =
        seed_file!([
          %{
            "type" => "hue",
            "name" => "Hue A",
            "host" => "192.0.2.41",
            "credentials" => %{"api_key" => "synthetic-key"}
          }
        ])

      assert {:ok, 1} = BridgeSeeds.seed_from_file(good)
      assert Repo.get_by!(Bridge, host: "192.0.2.41").credentials.api_key == "synthetic-key"

      # Control: the loader already refuses an empty credentials object.
      empty =
        seed_file!([
          %{"type" => "hue", "name" => "Hue B", "host" => "192.0.2.42", "credentials" => %{}}
        ])

      assert {:error, {:invalid_bridge_entry, 0, "credentials must be a non-empty object"}} =
               BridgeSeeds.seed_from_file(empty)

      misspelled =
        seed_file!([
          %{
            "type" => "hue",
            "name" => "Hue C",
            "host" => "192.0.2.43",
            "credentials" => %{"apikey" => "synthetic-key"}
          }
        ])

      result = BridgeSeeds.seed_from_file(misspelled)
      created = Repo.get_by(Bridge, host: "192.0.2.43")

      assert {:error, _reason} = result
      assert created == nil
    end
  end

  # -- Bridge-import retention --------------------------------------------------------------

  defmodule FakeHomeAssistant do
    @moduledoc false

    def connect(_host, _token), do: Agent.start_link(fn -> :connected end)
    def request(_connection, _type, _params), do: {:ok, []}
  end

  describe "BH-IMPB-5: the import just fetched is kept and is the latest import" do
    test "imports stamped ahead of the clock do not displace a new import" do
      previous_client = Application.get_env(:hueworks, :ha_import_client)
      Application.put_env(:hueworks, :ha_import_client, FakeHomeAssistant)
      on_exit(fn -> restore_app_env(:hueworks, :ha_import_client, previous_client) end)

      bridge = ha_bridge!("192.0.2.47")

      # Control: with no history the fetched import is stored and is the latest one.
      assert {:ok, first} = Pipeline.create_import(bridge)
      assert Repo.get(BridgeImport, first.id)
      assert Bridges.latest_import(bridge).id == first.id

      # Five imports recorded while the host clock ran a day fast, before it was corrected.
      ahead = DateTime.utc_now() |> DateTime.add(86_400, :second) |> DateTime.truncate(:second)

      for _ <- 1..5 do
        Repo.insert!(%BridgeImport{
          bridge_id: bridge.id,
          raw_blob: %{},
          normalized_blob: %{},
          review_blob: %{},
          status: :applied,
          imported_at: ahead
        })
      end

      assert {:ok, fresh} = Pipeline.create_import(bridge)

      assert Repo.get(BridgeImport, fresh.id) != nil
      assert Bridges.latest_import(bridge).id == fresh.id
    end
  end

  # -- Questions -------------------------------------------------------------------------

  describe "BH-IMPB-6: a disabled bridge is not commanded" do
    # Ian, 2026-11-29: disabled means off. Every command resolves its bridge through one of
    # these four loaders, so refusing here stops dispatch for every entry point.
    test "none of the four bridge types hands a disabled bridge to the dispatcher" do
      bridge = fn type, enabled, credentials ->
        insert_bridge!(%{
          type: type,
          name: "#{type} #{enabled}",
          host: "192.0.2.#{40 + System.unique_integer([:positive, :monotonic])}",
          credentials: credentials,
          enabled: enabled
        })
      end

      hue = %{"api_key" => "synthetic"}

      # Control: observation already refuses a disabled bridge.
      disabled_hue = bridge.(:hue, false, hue)

      manager =
        start_supervised!(
          {GenericEventStream,
           name: :impb_disabled_stream,
           bridge_type: :hue,
           connection_module: FakeStreamConnection,
           readiness_fun: fn -> true end}
        )

      assert {:error, :bridge_unavailable} = GenericEventStream.refresh(manager, disabled_hue.id)
      assert %{connection_refs: refs} = :sys.get_state(manager)
      assert refs == %{}

      # Control: an enabled bridge resolves its address and key.
      enabled_hue = bridge.(:hue, true, hue)
      assert {:ok, _host, "synthetic"} = HueBridge.credentials_for(%{bridge_id: enabled_hue.id})

      disabled = [
        hue: {HueBridge, :credentials_for, disabled_hue},
        ha:
          {Hueworks.Control.HomeAssistantBridge, :credentials_for,
           bridge.(:ha, false, %{"token" => "synthetic"})},
        caseta:
          {Hueworks.Control.CasetaBridge, :connection_for,
           bridge.(:caseta, false, %{
             "cert_path" => "cert",
             "key_path" => "key",
             "cacert_path" => "ca"
           })},
        z2m:
          {Hueworks.Control.Z2MBridge, :connection_for,
           bridge.(:z2m, false, %{"base_topic" => "zigbee2mqtt", "broker_port" => 1883})}
      ]

      resolved =
        for {type, {module, function, row}} <- disabled, into: %{} do
          {type, apply(module, function, [%{bridge_id: row.id}])}
        end

      assert resolved == Map.new(disabled, fn {type, _} -> {type, {:error, :bridge_disabled}} end)
    end
  end

  describe "BH-IMPB-7: deleting a Caseta bridge deletes the credential files stored for it" do
    # Ian, 2026-11-29: the files go with the bridge, but only files inside HueWorks' own
    # credentials folder. A seeded bridge can point at files kept somewhere else.
    test "files inside the credentials folder are removed and files elsewhere are left" do
      base =
        Path.join(
          System.tmp_dir!(),
          "hueworks-bug-hunt-credentials-#{System.unique_integer([:positive])}"
        )

      root = Path.join(base, "credentials")
      elsewhere = Path.join(base, "elsewhere")
      File.mkdir_p!(Path.join(root, "caseta"))
      File.mkdir_p!(elsewhere)

      previous = Application.get_env(:hueworks, :credentials_root)
      Application.put_env(:hueworks, :credentials_root, root)

      on_exit(fn ->
        restore_app_env(:hueworks, :credentials_root, previous)
        File.rm_rf(base)
      end)

      write_files = fn dir, prefix ->
        for name <- ["cert", "key", "ca"], into: %{} do
          path = Path.join(dir, "#{prefix}-#{name}.pem")
          File.write!(path, "synthetic")
          {name, path}
        end
      end

      caseta = fn host, paths ->
        insert_bridge!(%{
          type: :caseta,
          name: "Caseta #{host}",
          host: host,
          credentials: %{
            "cert_path" => paths["cert"],
            "key_path" => paths["key"],
            "cacert_path" => paths["ca"]
          },
          enabled: true
        })
      end

      stored = write_files.(Path.join(root, "caseta"), "stored")
      kept_elsewhere = write_files.(elsewhere, "seeded")
      stored_bridge = caseta.("192.0.2.61", stored)
      seeded_bridge = caseta.("192.0.2.62", kept_elsewhere)

      # Control: files outside the credentials folder are not HueWorks' to remove.
      assert {:ok, _deleted} = Bridges.delete_bridge(seeded_bridge)
      assert Enum.all?(Map.values(kept_elsewhere), &File.exists?/1)

      assert {:ok, _deleted} = Bridges.delete_bridge(stored_bridge)
      assert stored |> Map.values() |> Enum.filter(&File.exists?/1) == []
    end
  end

  describe "BH-IMPB-8: re-seeding a bridge that is already set up changes only what the file states" do
    test "a re-seed that only changes the API key keeps import_complete and enabled" do
      entry = %{"type" => "hue", "name" => "Hue", "host" => "192.0.2.45"}

      first = seed_file!([Map.put(entry, "credentials", %{"api_key" => "synthetic-old"})])
      assert {:ok, 1} = BridgeSeeds.seed_from_file(first)

      bridge = Repo.get_by!(Bridge, host: "192.0.2.45")

      bridge
      |> Bridge.changeset(%{import_complete: true, enabled: false})
      |> Repo.update!()

      second = seed_file!([Map.put(entry, "credentials", %{"api_key" => "synthetic-new"})])
      assert {:ok, 1} = BridgeSeeds.seed_from_file(second)

      reseeded = Repo.get!(Bridge, bridge.id)
      assert reseeded.credentials.api_key == "synthetic-new"
      assert {reseeded.import_complete, reseeded.enabled} == {true, false}
    end

    # A Home Assistant bridge connected by browser sign-in is re-seeded with a manual token,
    # which is the recovery path when the sign-in has stopped working.
    test "a re-seed with a manual token replaces a browser sign-in" do
      bridge =
        insert_bridge!(%{
          type: :ha,
          name: "Home Assistant",
          host: "192.0.2.46:8123",
          credentials: %{
            "auth_type" => "oauth",
            "access_token" => "synthetic-access",
            "refresh_token" => "synthetic-refresh",
            "expires_at" => 4_102_444_800,
            "client_id" => "http://hueworks.test/",
            "auth_status" => "ready"
          },
          enabled: true
        })

      file =
        seed_file!([
          %{
            "type" => "ha",
            "name" => "Home Assistant",
            "host" => "192.0.2.46:8123",
            "credentials" => %{"token" => "synthetic-manual"}
          }
        ])

      assert {:ok, 1} = BridgeSeeds.seed_from_file(file)
      reseeded = Repo.get!(Bridge, bridge.id)

      # Control: the seeded token was stored.
      assert reseeded.credentials.token == "synthetic-manual"

      assert reseeded.credentials.auth_type == "manual"

      assert Hueworks.HomeAssistant.TokenProvider.token_for(bridge.id) ==
               {:ok, "synthetic-manual"}
    end
  end

  # -- Helpers ---------------------------------------------------------------------------

  defp ha_bridge!(host \\ "192.0.2.30") do
    insert_bridge!(%{
      type: :ha,
      name: "Home Assistant",
      host: host,
      credentials: %{"token" => "synthetic-token"},
      enabled: true
    })
  end

  defp ha_state(bridge) do
    %{
      bridge: bridge,
      token: "synthetic-token",
      next_id: 1,
      pending_subscriptions: [],
      lights: %{},
      groups: %{},
      group_members: %{},
      last_refresh_at: 0
    }
  end

  defp scene_event(entity_ids) do
    Jason.encode!(%{
      "type" => "event",
      "event" => %{
        "event_type" => "call_service",
        "data" => %{
          "domain" => "scene",
          "service" => "turn_on",
          "service_data" => %{"entity_id" => entity_ids}
        }
      }
    })
  end

  defp seed_file!(bridges) do
    dir = Path.join(System.tmp_dir!(), "hueworks-impb-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    path = Path.join(dir, "seed.json")
    File.write!(path, Jason.encode!(%{"bridges" => bridges}))
    path
  end
end
