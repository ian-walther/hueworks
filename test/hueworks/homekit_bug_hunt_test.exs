defmodule Hueworks.HomeKitBugHuntTest do
  @moduledoc """
  Pre-release bug hunt, HK chunk. Every test is tagged `:bug_hunt` and excluded from the
  default run; see `planning/bug-hunt/00-plan.md`.

  Nothing here leaves localhost. The HAP listener tests start only the real Bandit child
  of `Hueworks.HomeKit.HAP` on 127.0.0.1, without the library's storage or mDNS children,
  and the mDNS tests build and encode a responder answer in memory.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.AppSettings
  alias Hueworks.Control.{DesiredState, State}
  alias Hueworks.HomeKit.{AccessoryGraph, Bridge, Config, PairingState, ValueStore, Writer}
  alias Hueworks.Lights
  alias Hueworks.Repo
  alias Hueworks.Schemas

  defmodule PairedStub do
    def paired?(_data_path), do: true
  end

  defmodule ListenerOnlyHAP do
    # `Hueworks.HomeKit.HAP.start_link/1` is `Supervisor.start_link/2` over five children
    # with `:rest_for_one`. With `:homekit_bug_hunt_start_listener` set, this starts the
    # last of them, the real Bandit listener spec, the same way, so a port conflict fails
    # exactly as it does in production while the CubDB storage and mDNS advertisement
    # children stay out of the test. Without the flag it starts an empty supervisor, which
    # is the control: the bridge reports a started HAP server as running.
    def start_link(%HAP.AccessoryServer{} = accessory_server) do
      children =
        if Application.get_env(:hueworks, :homekit_bug_hunt_start_listener, false) do
          [accessory_server |> Hueworks.HomeKit.HAP.child_specs() |> List.last()]
        else
          []
        end

      Supervisor.start_link(children, strategy: :rest_for_one)
    end
  end

  defmodule Mdns do
    # The answer mdns_lite sends for a `_hap._tcp.local` browse, built the way
    # `HAP.Discovery.reload/0` registers the service (vendor/hap/lib/hap/discovery.ex:20-38)
    # and `MdnsLite.Responder.run_query/4` and `send_response/4` answer it
    # (deps/mdns_lite/lib/mdns_lite/responder.ex:248-274).
    import MdnsLite.DNS

    def browse_answer(instance_name) do
      options =
        %{hosts: ["hueworks"]}
        |> MdnsLite.Options.new()
        |> MdnsLite.Options.add_service(%{
          id: :hueworks_bug_hunt,
          instance_name: instance_name,
          protocol: "hap",
          transport: "tcp",
          port: 51_827,
          txt_payload: ["c#=1", "sf=1"]
        })

      table = MdnsLite.Table.Builder.from_options(options)
      if_info = %MdnsLite.IfInfo{ipv4_address: {127, 0, 0, 1}}
      query = dns_query(class: :in, type: :ptr, domain: ~c"_hap._tcp.local")
      answer = MdnsLite.Table.query(table, query, if_info)
      additional = MdnsLite.Table.additional_records(table, answer, if_info)

      packet =
        dns_rec(
          header: dns_header(id: 0, qr: true, aa: true),
          qdlist: [],
          anlist: answer,
          nslist: [],
          arlist: additional
        )

      {:ok, MdnsLite.DNS.encode(packet)}
    rescue
      error -> {:raised, Exception.message(error)}
    end
  end

  setup do
    :ok = Writer.discard_pending()
    Repo.delete_all(Schemas.AppSetting)

    env = [
      control_executor_enabled: false,
      homekit_pairing_state_module: PairedStub,
      homekit_hap_module: ListenerOnlyHAP,
      homekit_bind_ip: {127, 0, 0, 1}
    ]

    originals =
      Map.new([:homekit_port, :homekit_bug_hunt_start_listener | Keyword.keys(env)], fn key ->
        {key, Application.fetch_env(:hueworks, key)}
      end)

    for {key, value} <- env, do: Application.put_env(:hueworks, key, value)

    on_exit(fn ->
      for {key, original} <- originals do
        case original do
          {:ok, value} -> Application.put_env(:hueworks, key, value)
          :error -> Application.delete_env(:hueworks, key)
        end
      end

      Writer.discard_pending()
    end)

    area = Repo.insert!(%Schemas.Area{name: "Hunt Area"})

    source =
      Repo.insert!(%Schemas.Bridge{
        name: "Hunt Hue",
        type: :hue,
        host: "192.0.2.1",
        enabled: true,
        credentials: %{api_key: "test-only"}
      })

    %{area: area, source: source}
  end

  describe "a HAP server that cannot start" do
    @tag capture_log: true
    test "leaves the bridge process running and reporting not running", %{
      area: area,
      source: source
    } do
      insert_light!(area, source, "1", homekit_export_mode: :switch)

      # Control: when the HAP supervisor starts, the bridge reports running.
      {:ok, bridge} = start_supervised({Bridge, []}, restart: :temporary)
      assert %{running?: true} = bridge_status(bridge)
      :ok = stop_supervised(Bridge)

      # Another process already listens on HOMEKIT_PORT.
      {:ok, squatter} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      on_exit(fn -> :gen_tcp.close(squatter) end)
      {:ok, {_address, taken_port}} = :inet.sockname(squatter)
      Application.put_env(:hueworks, :homekit_port, taken_port)
      Application.put_env(:hueworks, :homekit_bug_hunt_start_listener, true)

      {:ok, bridge} = start_supervised({Bridge, []}, restart: :temporary)

      # `handle_continue(:reload)` runs before this call is served.
      assert %{running?: false} = bridge_status(bridge)
    end

    @tag capture_log: true
    test "does not stop the bridge's supervisor or its siblings", %{area: area, source: source} do
      insert_light!(area, source, "1", homekit_export_mode: :switch)

      {:ok, squatter} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      on_exit(fn -> :gen_tcp.close(squatter) end)
      {:ok, {_address, taken_port}} = :inet.sockname(squatter)
      Application.put_env(:hueworks, :homekit_port, taken_port)
      Application.put_env(:hueworks, :homekit_bug_hunt_start_listener, true)

      # Stand-in for `Hueworks.Supervisor` (lib/hueworks/application.ex:10): one_for_one,
      # default restart intensity, the bridge as a permanent child beside other children.
      children = [
        Supervisor.child_spec({Agent, fn -> :sibling end}, id: :sibling),
        Bridge
      ]

      {:ok, supervisor} =
        start_supervised(%{
          id: :stand_in_application_supervisor,
          start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]},
          type: :supervisor,
          restart: :temporary
        })

      monitor = Process.monitor(supervisor)

      receive do
        {:DOWN, ^monitor, :process, ^supervisor, reason} ->
          flunk("the supervisor holding the HomeKit bridge stopped: #{inspect(reason)}")
      after
        1_000 -> :ok
      end

      assert %{running?: false} = Bridge.status()
    end
  end

  describe "the HomeKit bridge name" do
    test "is either refused when saved or can be advertised over mDNS" do
      # Control: the default name and a 63-byte name are advertised.
      for name <- ["HueWorks", String.duplicate("a", 63)] do
        assert {:ok, packet} = Mdns.browse_answer(saved_bridge_name!(name))
        assert :binary.match(packet, name) != :nomatch
      end

      unadvertisable =
        for name <- [String.duplicate("a", 64), "Дом", "Home 🏠"],
            {:ok, advertised} <- [save_bridge_name(name)],
            {:raised, message} <- [Mdns.browse_answer(advertised)] do
          {name, message}
        end

      assert unadvertisable == []
    end

    test "is advertised as one UTF-8 DNS-SD instance label" do
      # Control: an ASCII name with a space and an apostrophe is one label.
      assert {:ok, packet} = Mdns.browse_answer(saved_bridge_name!("Ian's Lights"))
      assert :binary.match(packet, label("Ian's Lights")) != :nomatch

      mangled =
        for name <- ["Küche", "Home v1.2"],
            {:ok, advertised} <- [save_bridge_name(name)],
            {:ok, packet} <- [Mdns.browse_answer(advertised)],
            :binary.match(packet, label(name)) == :nomatch do
          name
        end

      assert mangled == []
    end

    test "a stored name that cannot be advertised falls back to the default" do
      for stored <- [String.duplicate("a", 64), "Дом", "Home v1.2"] do
        assert Config.from_settings(%Schemas.AppSetting{homekit_bridge_name: stored}).bridge_name ==
                 "HueWorks"
      end

      assert Config.from_settings(%Schemas.AppSetting{homekit_bridge_name: "Ian's Lights"}).bridge_name ==
               "Ian's Lights"
    end
  end

  describe "pairing state on an unusable data path" do
    test "paired?/1 answers false without taking the caller down" do
      blocker =
        Path.join(System.tmp_dir!(), "hueworks_bh_hk_#{System.unique_integer([:positive])}")

      File.write!(blocker, "not a directory")
      on_exit(fn -> File.rm(blocker) end)
      data_path = Path.join(blocker, "homekit")

      # Control: a usable, empty data path reads as not paired.
      usable = blocker <> "_dir"
      on_exit(fn -> File.rm_rf(usable) end)
      assert run_unlinked(fn -> PairingState.paired?(usable) end) == {:returned, false}

      assert run_unlinked(fn -> PairingState.paired?(data_path) end) == {:returned, false}
    end
  end

  describe "the bridge with an unusable pairing data path" do
    @tag capture_log: true
    test "starts and reports not running" do
      blocker =
        Path.join(System.tmp_dir!(), "hueworks_bh_hk_#{System.unique_integer([:positive])}")

      File.write!(blocker, "not a directory")
      on_exit(fn -> File.rm(blocker) end)

      original_data_path = Application.fetch_env(:hueworks, :homekit_data_path)

      on_exit(fn ->
        case original_data_path do
          {:ok, value} -> Application.put_env(:hueworks, :homekit_data_path, value)
          :error -> Application.delete_env(:hueworks, :homekit_data_path)
        end
      end)

      # Control: with the stubbed pairing state and nothing exposed, the bridge idles.
      {:ok, bridge} = start_supervised({Bridge, []}, restart: :temporary)
      assert %{running?: false} = bridge_status(bridge)
      :ok = stop_supervised(Bridge)

      # The real pairing state, as at boot, reading a data path that cannot be opened.
      Application.put_env(:hueworks, :homekit_pairing_state_module, PairingState)
      Application.put_env(:hueworks, :homekit_data_path, Path.join(blocker, "homekit"))

      {:ok, bridge} = start_supervised({Bridge, []}, restart: :temporary)
      assert %{running?: false} = bridge_status(bridge)
    end
  end

  describe "accessory names" do
    test "a published name fits the maximum length its Name characteristic declares", %{
      area: area,
      source: source
    } do
      light = insert_light!(area, source, "1", homekit_export_mode: :light)

      long_name =
        "Living Room Ceiling Recessed Light Front Left Zigbee Bulb 3 (TRADFRI LED1836G9)"

      assert String.length(long_name) > HAP.Characteristics.Name.max_length()
      assert {:ok, _light} = Lights.update_display_name(light, %{display_name: long_name})

      assert {:ok, server, _topology} = AccessoryGraph.build()
      accessory = Enum.find(server.accessories, &(&1.serial_number == "light-#{light.id}"))

      # Control: the name reaches the accessory.
      assert String.starts_with?(long_name, String.slice(accessory.name, 0, 20))

      assert String.length(accessory.name) <= HAP.Characteristics.Name.max_length()
    end
  end

  describe "BH-SCN-5: a level sent to a light that is off switches it on (HomeKit)" do
    test "a brightness write to a light that is off turns it on at that brightness", %{
      area: area,
      source: source
    } do
      light = insert_light!(area, source, "1", homekit_export_mode: :light)
      DesiredState.put(:light, light.id, %{power: :off})
      State.put(:light, light.id, %{power: :off, brightness: 30})

      # Control: HomeKit is told the write succeeded.
      assert :ok =
               ValueStore.put_value(60, kind: :light, id: light.id, characteristic: :brightness)

      :ok = Writer.flush()

      assert %{power: :on, brightness: 60} = DesiredState.get(:light, light.id)
    end
  end

  describe "BH-HK-6: a brightness write with no On is a power request while a scene is active" do
    test "a brightness of zero is a power-off request even while a scene is active", %{
      area: area,
      source: source
    } do
      light = insert_light!(area, source, "1", homekit_export_mode: :light)
      DesiredState.put(:light, light.id, %{power: :on, brightness: 50})
      State.put(:light, light.id, %{power: :on, brightness: 50})
      opts = [kind: :light, id: light.id, characteristic: :brightness]

      # Control: with no scene active, brightness 0 is accepted.
      assert :ok = ValueStore.put_value(0, opts)
      :ok = Writer.discard_pending()

      scene = Repo.insert!(%Schemas.Scene{name: "Hunt Scene", area_id: area.id})
      {:ok, _active} = Hueworks.ActiveScenes.set_active(scene)

      # Power is always allowed while a scene is active; On=false is accepted here.
      assert :ok = ValueStore.put_value(false, kind: :light, id: light.id)
      :ok = Writer.discard_pending()

      assert ValueStore.put_value(0, opts) == :ok
    end

    test "a brightness above zero turns on a light that was switched off by hand", %{
      area: area,
      source: source
    } do
      brightness = fn light, value ->
        result =
          ValueStore.put_value(value, kind: :light, id: light.id, characteristic: :brightness)

        :ok = Writer.flush()
        result
      end

      off_light = insert_light!(area, source, "1", homekit_export_mode: :light)
      lit_light = insert_light!(area, source, "2", homekit_export_mode: :light)
      forced_light = insert_light!(area, source, "3", homekit_export_mode: :light)

      {:ok, state} = Hueworks.Scenes.create_light_state("Half", :manual, %{"brightness" => 50})
      {:ok, scene} = Hueworks.Scenes.create_scene(%{name: "Evening", area_id: area.id})

      {:ok, _} =
        Hueworks.Scenes.replace_scene_components(scene, [
          %{
            name: "All",
            light_ids: [off_light.id, lit_light.id, forced_light.id],
            light_state_id: state.id,
            light_defaults: %{forced_light.id => :force_off}
          }
        ])

      {:ok, _diff, _updated} = Hueworks.Scenes.activate_scene(scene.id)

      assert {:ok, _attrs} =
               Hueworks.Lights.ManualControl.apply_power_action(area.id, [off_light.id], :off)

      State.put(:light, off_light.id, %{power: :off, brightness: 50})
      State.put(:light, lit_light.id, %{power: :on, brightness: 50})
      State.put(:light, forced_light.id, %{power: :off, brightness: 50})
      assert DesiredState.get(:light, off_light.id) == %{power: :off}
      assert DesiredState.get(:light, lit_light.id) == %{power: :on, brightness: 50}
      assert DesiredState.get(:light, forced_light.id) == %{power: :off}

      # Control: the scene owns the level of a light that is on, so the write is refused.
      assert {:error, _read_only} = brightness.(lit_light, 60)
      assert DesiredState.get(:light, lit_light.id) == %{power: :on, brightness: 50}

      # Control: a light the scene holds Force Off stays off.
      _ = brightness.(forced_light, 60)
      assert DesiredState.get(:light, forced_light.id) == %{power: :off}

      assert :ok = brightness.(off_light, 60)
      assert DesiredState.get(:light, off_light.id) == %{power: :on, brightness: 50}
    end

    test "an accepted brightness that became a scene power-on reads back as the scene's level",
         %{area: area, source: source} do
      light = insert_light!(area, source, "1", homekit_export_mode: :light)
      {:ok, state} = Hueworks.Scenes.create_light_state("Half", :manual, %{"brightness" => 50})
      {:ok, scene} = Hueworks.Scenes.create_scene(%{name: "Evening", area_id: area.id})

      {:ok, _} =
        Hueworks.Scenes.replace_scene_components(scene, [
          %{name: "All", light_ids: [light.id], light_state_id: state.id}
        ])

      {:ok, _diff, _updated} = Hueworks.Scenes.activate_scene(scene.id)

      assert {:ok, _attrs} =
               Hueworks.Lights.ManualControl.apply_power_action(area.id, [light.id], :off)

      State.put(:light, light.id, %{power: :off, brightness: 50})
      opts = [kind: :light, id: light.id, characteristic: :brightness]

      # Control: until it is applied, HomeKit reads back the value it wrote.
      assert :ok = ValueStore.put_value(60, opts)
      assert ValueStore.get_value(opts) == {:ok, 60}
      :ok = Writer.flush()

      assert DesiredState.get(:light, light.id) == %{power: :on, brightness: 50}
      assert ValueStore.get_value(opts) == {:ok, 50}
    end
  end

  describe "BH-HK-7: the HomeKit identity is generated once and stored with the pairing data" do
    setup do
      previous_name = System.get_env("HUEWORKS_INSTANCE_NAME")
      previous_path = Application.fetch_env(:hueworks, :homekit_data_path)
      # These tests read real pairing data from temporary directories.
      Application.put_env(:hueworks, :homekit_pairing_state_module, PairingState)

      on_exit(fn ->
        if previous_name,
          do: System.put_env("HUEWORKS_INSTANCE_NAME", previous_name),
          else: System.delete_env("HUEWORKS_INSTANCE_NAME")

        case previous_path do
          {:ok, path} -> Application.put_env(:hueworks, :homekit_data_path, path)
          :error -> Application.delete_env(:hueworks, :homekit_data_path)
        end
      end)

      data_path = fn label ->
        path =
          Path.join(
            System.tmp_dir!(),
            "hueworks-bug-hunt-homekit-#{label}-#{System.unique_integer([:positive])}"
          )

        on_exit(fn -> File.rm_rf(path) end)
        path
      end

      identity_at = fn path ->
        Application.put_env(:hueworks, :homekit_data_path, path)
        config = Config.from_settings(AppSettings.get_global())
        {config.identifier, config.setup_id, config.pairing_code}
      end

      {:ok, data_path: data_path, identity_at: identity_at}
    end

    test "the identity survives an instance rename", %{data_path: data_path, identity_at: at} do
      path = data_path.("rename")

      # Control: the identity is stable for one instance name.
      System.put_env("HUEWORKS_INSTANCE_NAME", "hunt-one")
      first = at.(path)
      assert at.(path) == first

      System.put_env("HUEWORKS_INSTANCE_NAME", "hunt-two")
      assert at.(path) == first
    end

    test "two installs with the same instance name do not share an identity or a pairing code",
         %{data_path: data_path, identity_at: at} do
      System.put_env("HUEWORKS_INSTANCE_NAME", "hunt-one")

      # Control: an install that was paired before this change keeps the identity it was
      # paired with. These are the values derived from the name "hunt-one" today.
      paired = data_path.("paired")
      {:ok, db} = CubDB.start_link(paired)
      :ok = CubDB.put(db, :pairings, %{"controller-1" => %{}})
      :ok = CubDB.stop(db)
      assert at.(paired) == {"46:AE:0C:E4:BA:27", "56U7", "232-10-952"}

      {identifier_a, _setup_a, code_a} = at.(data_path.("fresh-a"))
      {identifier_b, _setup_b, code_b} = at.(data_path.("fresh-b"))

      assert identifier_a != identifier_b
      assert code_a != code_b
    end
  end

  defp insert_light!(area, source, source_id, attrs) do
    Repo.insert!(
      struct!(
        %Schemas.Light{
          name: "hunt.light.#{source_id}",
          source: :hue,
          source_id: source_id,
          bridge_id: source.id,
          area_id: area.id
        },
        attrs
      )
    )
  end

  defp bridge_status(bridge) do
    GenServer.call(bridge, :status)
  catch
    :exit, reason -> {:bridge_exited, reason}
  end

  # Saves the name through the settings context and returns what the accessory server
  # would be named, which is what `HAP.Discovery` advertises.
  defp save_bridge_name(name) do
    attrs = %{
      latitude: 40.0,
      longitude: -75.0,
      timezone: "Etc/UTC",
      homekit_bridge_name: name
    }

    with {:ok, _settings} <- AppSettings.upsert_global(attrs) do
      {:ok, Config.from_settings(AppSettings.get_global()).bridge_name}
    end
  end

  defp saved_bridge_name!(name) do
    assert {:ok, ^name} = save_bridge_name(name)
    name
  end

  defp label(name), do: <<byte_size(name)::8, name::binary>>

  # Runs `fun` in a process that is neither linked to nor supervised by the test, and
  # reports whether it returned or was killed.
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
