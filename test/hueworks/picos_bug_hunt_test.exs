defmodule Hueworks.PicosBugHuntTest do
  @moduledoc """
  Failing reproductions for Pico (PIC) bug-hunt candidates.
  Excluded from the default run; use `mix test test/hueworks/picos_bug_hunt_test.exs --only bug_hunt`.

  BH-PIC-1 drives the real `Hueworks.Import.Fetch.Caseta` fetcher, which has no
  injection seam for its socket and a fixed LEAP port (`CasetaLeap` @bridge_port
  8081). The test therefore binds a TLS listener on 127.0.0.1:8081 with key
  material generated at run time by `:public_key.pkix_test_data/1`. Nothing
  leaves localhost and no certificate is read from disk except the ones the
  test writes into a temporary directory.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.Areas
  alias Hueworks.Control.{DesiredState, ImportRefresh}
  alias Hueworks.DomainEvents
  alias Hueworks.Picos
  alias Hueworks.Schemas.{Area, Light, PicoButton, PicoDevice}
  alias Hueworks.Subscription.{CasetaEventStream, GenericEventStream}

  @leap_port 8081

  # -- fixtures ---------------------------------------------------------------

  defp insert_caseta_bridge(attrs) do
    defaults = %{
      type: :caseta,
      name: "Caseta",
      host: "10.0.0.50",
      credentials: %{
        "cert_path" => "/credentials/caseta.crt",
        "key_path" => "/credentials/caseta.key",
        "cacert_path" => "/credentials/caseta-ca.crt"
      },
      enabled: true,
      import_complete: true
    }

    insert_bridge!(Map.merge(defaults, attrs))
  end

  defp insert_light(bridge, area, name, source_id) do
    Repo.insert!(%Light{
      name: name,
      source: :caseta,
      source_id: source_id,
      bridge_id: bridge.id,
      area_id: area.id,
      enabled: true
    })
  end

  # The snapshot shape `Hueworks.Import.Fetch.Caseta.fetch_for_bridge/1` returns:
  # one dimmer (zone 42) and one five-button Pico, both in Lutron area 100.
  defp raw_snapshot do
    %{
      lights: [%{zone_id: "42", area_id: "100", name: "Kitchen / Dimmer"}],
      pico_buttons:
        for {button_id, number} <- [{"1", 2}, {"2", 3}, {"3", 4}, {"4", 5}, {"5", 6}] do
          %{
            button_id: button_id,
            button_number: number,
            parent_device_id: "device-1",
            device_name: "Kitchen Pico",
            area_id: "100"
          }
        end
    }
  end

  defp stored_button(device_id, source_id) do
    Repo.one!(
      from(pb in PicoButton,
        where: pb.pico_device_id == ^device_id and pb.source_id == ^source_id
      )
    )
  end

  # -- localhost LEAP listener (BH-PIC-1 only) ---------------------------------

  defp write_synthetic_tls_material! do
    dir = Path.join(System.tmp_dir!(), "hueworks-pic-hunt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    chain = [digest: :sha256, key: {:rsa, 2048, 65_537}]

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: chain, intermediates: [], peer: chain},
        client_chain: %{root: chain, intermediates: [], peer: chain}
      })

    {key_type, key_der} = client[:key]
    write_pem!(dir, "client.crt", [{:Certificate, client[:cert], :not_encrypted}])
    write_pem!(dir, "client.key", [{key_type, key_der, :not_encrypted}])
    write_pem!(dir, "ca.crt", Enum.map(client[:cacerts], &{:Certificate, &1, :not_encrypted}))

    credentials = %{
      "cert_path" => Path.join(dir, "client.crt"),
      "key_path" => Path.join(dir, "client.key"),
      "cacert_path" => Path.join(dir, "ca.crt")
    }

    {server, credentials}
  end

  defp write_pem!(dir, name, entries) do
    File.write!(Path.join(dir, name), :public_key.pem_encode(entries))
  end

  defp listen_for_leap!(server) do
    case :ssl.listen(@leap_port,
           cert: server[:cert],
           key: server[:key],
           cacerts: server[:cacerts],
           versions: [:"tlsv1.2"],
           reuseaddr: true,
           active: false,
           mode: :binary,
           packet: :line,
           ip: {127, 0, 0, 1}
         ) do
      {:ok, listen} ->
        listen

      {:error, reason} ->
        flunk(
          "fixture problem, not the bug: cannot bind 127.0.0.1:#{@leap_port} (#{inspect(reason)})"
        )
    end
  end

  # Serves exactly one LEAP connection. `script` maps a request URL to a reply
  # map, or to `:close` to drop the connection instead of answering.
  defp serve_one_leap_connection(listen, script) do
    spawn(fn ->
      with {:ok, socket} <- :ssl.transport_accept(listen, 10_000),
           {:ok, socket} <- :ssl.handshake(socket, 10_000) do
        leap_loop(socket, script)
      end
    end)

    :ok
  end

  defp leap_loop(socket, script) do
    with {:ok, line} <- :ssl.recv(socket, 0, 10_000),
         {:ok, %{"Header" => %{"Url" => url}}} <- Jason.decode(line),
         reply when is_map(reply) <- Map.get(script, url),
         :ok <- :ssl.send(socket, Jason.encode!(reply) <> "\r\n") do
      leap_loop(socket, script)
    else
      _ -> :ssl.close(socket)
    end
  end

  defp leap_devices do
    %{
      "CommuniqueType" => "ReadResponse",
      "Header" => %{"StatusCode" => "200 OK", "Url" => "/device"},
      "Body" => %{
        "Devices" => [
          %{
            "href" => "/device/5",
            "Name" => "Dimmer",
            "FullyQualifiedName" => ["Kitchen", "Dimmer"],
            "LocalZones" => [%{"href" => "/zone/42"}],
            "AssociatedArea" => %{"href" => "/area/100"}
          },
          %{
            "href" => "/device/9",
            "Name" => "Pico",
            "FullyQualifiedName" => ["Kitchen", "Pico"],
            "ButtonGroups" => [%{"href" => "/buttongroup/2"}],
            "AssociatedArea" => %{"href" => "/area/100"}
          }
        ]
      }
    }
  end

  defp leap_buttons do
    %{
      "CommuniqueType" => "ReadResponse",
      "Header" => %{"StatusCode" => "200 OK", "Url" => "/button"},
      "Body" => %{
        "Buttons" =>
          for number <- 0..4 do
            %{
              "href" => "/button/#{101 + number}",
              "ButtonNumber" => number,
              "Parent" => %{"href" => "/buttongroup/2"}
            }
          end
      }
    }
  end

  # -- runtime refresh observation (BH-PIC-5 only) -------------------------------

  # `CasetaEventStream.Connection.refresh/2` is the only code that subscribes
  # buttons on an already-connected LEAP stream, and it has two entry points:
  # a `{:refresh, bridge_id}` call to the named stream manager, and the
  # `ImportRefresh` worker reacting to a domain event (off in the test config).
  # This watches both without contacting a bridge: the test process stands in
  # for the stream manager's registered name, and a private `ImportRefresh`
  # worker reports instead of running `BridgeRefresh`.
  defp observe_runtime_refresh_requests! do
    test_pid = self()
    app_stream = Process.whereis(CasetaEventStream)
    if app_stream, do: Process.unregister(CasetaEventStream)
    Process.register(test_pid, CasetaEventStream)

    on_exit(fn ->
      if app_stream && Process.alive?(app_stream) && Process.whereis(CasetaEventStream) == nil do
        Process.register(app_stream, CasetaEventStream)
      end
    end)

    start_supervised!({Task.Supervisor, name: :pic_hunt_refresh_tasks})

    start_supervised!(
      {ImportRefresh,
       name: :pic_hunt_import_refresh,
       task_supervisor: :pic_hunt_refresh_tasks,
       recover_on_start: false,
       refresh_fun: fn bridge_id ->
         send(test_pid, {:import_refresh_ran, bridge_id})
         :ok
       end}
    )

    :ok
  end

  # -- candidates --------------------------------------------------------------

  describe "BH-PIC-6: deleting a control group keeps a button's other groups" do
    # Ian, 2026-11-29: the deleted group is taken out of each button's targets, and a button
    # is unbound only when it has no target left.
    test "a button bound to two groups keeps the one that was not deleted" do
      area = Repo.insert!(%Area{name: "Den"})
      bridge = insert_caseta_bridge(%{})
      lamp = insert_light(bridge, area, "Lamp", "1")
      sconce = insert_light(bridge, area, "Sconce", "2")

      device =
        Repo.insert!(%PicoDevice{
          bridge_id: bridge.id,
          area_id: area.id,
          source_id: "device-1",
          name: "Den Pico",
          hardware_profile: "5_button",
          metadata: %{}
        })

      for n <- 1..2 do
        Repo.insert!(%PicoButton{
          pico_device_id: device.id,
          source_id: "#{n}",
          button_number: n + 1,
          slot_index: n - 1
        })
      end

      group = fn device, name, light ->
        {:ok, device} =
          Picos.save_control_group(device, %{
            "name" => name,
            "group_ids" => [],
            "light_ids" => [light.id]
          })

        {device, Enum.find(Picos.control_groups(device), &(&1["name"] == name))["id"]}
      end

      {device, lamps} = group.(device, "Lamps", lamp)
      {device, sconces} = group.(device, "Sconces", sconce)

      bind = fn button, targets ->
        assert {:ok, _button} =
                 Picos.assign_button_binding(device, button, %{
                   "action" => "toggle",
                   "target_kind" => "control_groups",
                   "target_ids" => targets
                 })
      end

      bind.("1", [lamps, sconces])
      bind.("2", [lamps])

      assert {:ok, _device} = Picos.delete_control_group(Picos.get_device(device.id), lamps)

      # Control: a button whose only group was deleted is unbound.
      assert stored_button(device.id, "2").action_type == nil

      kept = stored_button(device.id, "1")
      assert kept.action_type == "toggle_any_on"
      assert PicoButton.action_config_struct(kept).target_ids == [sconces]
    end
  end

  test "a Pico sync whose LEAP read fails keeps every Pico and its configuration" do
    {server, credentials} = write_synthetic_tls_material!()
    listen = listen_for_leap!(server)

    bridge = insert_caseta_bridge(%{host: "127.0.0.1", credentials: credentials})
    area = Repo.insert!(%Area{name: "Kitchen"})
    dimmer = insert_light(bridge, area, "Kitchen Dimmer", "42")

    # Control: a healthy read through the real fetcher creates the Pico.
    serve_one_leap_connection(listen, %{"/device" => leap_devices(), "/button" => leap_buttons()})
    assert {:ok, [device]} = Picos.sync_bridge_picos(bridge)
    assert device.source_id == "9"
    assert device.area_id == area.id
    assert Enum.map(device.buttons, & &1.source_id) == ~w(101 102 103 104 105)

    # The owner configures it.
    assert {:ok, device} =
             Picos.save_control_group(device, %{
               "name" => "Overhead",
               "group_ids" => [],
               "light_ids" => [dimmer.id]
             })

    [control_group] = Picos.control_groups(device)

    assert {:ok, _button} =
             Picos.assign_button_binding(device, "101", %{
               "action" => "toggle",
               "target_kind" => "control_groups",
               "target_ids" => [control_group["id"]]
             })

    assert {:ok, device} = Picos.update_display_name(device, %{display_name: "Sink Pico"})

    # The next sync connects, reads /device, and the connection drops before
    # /button is answered.
    serve_one_leap_connection(listen, %{"/device" => leap_devices(), "/button" => :close})
    failed_sync_result = Picos.sync_bridge_picos(bridge)
    after_failed_read = Picos.list_devices_for_bridge(bridge.id)

    # What an owner is left with once the bridge answers again.
    serve_one_leap_connection(listen, %{"/device" => leap_devices(), "/button" => leap_buttons()})
    {:ok, after_recovery} = Picos.sync_bridge_picos(bridge)

    recovery_facts =
      Enum.map(after_recovery, fn recovered ->
        %{
          same_row?: recovered.id == device.id,
          display_name: recovered.display_name,
          control_groups: Picos.control_groups(recovered),
          bound_buttons: Enum.count(recovered.buttons, &is_binary(&1.action_type))
        }
      end)

    assert Enum.map(after_failed_read, & &1.id) == [device.id],
           "the failed read returned #{inspect(failed_sync_result)} and left " <>
             "#{length(after_failed_read)} Pico rows; after the next healthy sync: " <>
             inspect(recovery_facts)

    assert {:error, _reason} = failed_sync_result

    [kept] = after_failed_read
    assert kept.display_name == "Sink Pico"
    assert Picos.control_groups(kept) == [control_group]
    assert stored_button(kept.id, "101").action_type == "toggle_any_on"
  end

  test "a sync leaves a configured Pico in its Area so its buttons keep working" do
    bridge = insert_caseta_bridge(%{host: "10.0.0.61"})
    kitchen = Repo.insert!(%Area{name: "Kitchen"})
    dining = Repo.insert!(%Area{name: "Dining"})
    dimmer = insert_light(bridge, kitchen, "Pendant Dimmer", "42")
    lamp = insert_light(bridge, kitchen, "Counter Lamp", "43")

    assert {:ok, [device]} = Picos.sync_bridge_picos(bridge, raw_snapshot())
    assert device.area_id == kitchen.id
    refute Picos.area_override?(device)

    assert {:ok, device} =
             Picos.save_control_group(device, %{
               "name" => "Counter",
               "group_ids" => [],
               "light_ids" => [lamp.id]
             })

    [control_group] = Picos.control_groups(device)

    for {button_source_id, action} <- [{"1", "on"}, {"5", "off"}] do
      assert {:ok, _button} =
               Picos.assign_button_binding(device, button_source_id, %{
                 "action" => action,
                 "target_kind" => "control_groups",
                 "target_ids" => [control_group["id"]]
               })
    end

    # Control: the binding works.
    assert :handled = Picos.handle_button_press(bridge.id, "1")
    assert DesiredState.get(:light, lamp.id)[:power] == :on

    # The owner moves the Caseta dimmer that shares the Pico's Lutron area to
    # another HueWorks Area. The Pico and the lamp it controls are untouched.
    dimmer |> Ecto.Changeset.change(area_id: dining.id) |> Repo.update!()

    assert {:ok, [synced]} = Picos.sync_bridge_picos(bridge, raw_snapshot())

    # The Pico page refuses this move for a configured Pico (:config_present).
    assert Picos.configured?(synced)

    assert :handled = Picos.handle_button_press(bridge.id, "5")

    assert DesiredState.get(:light, lamp.id)[:power] == :off,
           "the off button did nothing after the sync; Pico area_id is now " <>
             "#{inspect(synced.area_id)} (Kitchen is #{kitchen.id}, Dining is #{dining.id})"

    assert synced.area_id == kitchen.id
  end

  test "a button re-bound from custom lights to a control group controls that group" do
    bridge = insert_caseta_bridge(%{host: "10.0.0.62"})
    area = Repo.insert!(%Area{name: "Kitchen"})
    old_light = insert_light(bridge, area, "Old Target", "51")
    new_light = insert_light(bridge, area, "New Target", "52")

    assert {:ok, [device]} = Picos.sync_bridge_picos(bridge, raw_snapshot())
    assert {:ok, device} = Picos.set_device_area(device, area.id)

    # A custom-lights binding, as written by the five-button preset.
    assert {:ok, device} =
             Picos.save_five_button_preset(device, %{
               "primary_group_ids" => [],
               "primary_light_ids" => [old_light.id],
               "secondary_group_ids" => [],
               "secondary_light_ids" => []
             })

    assert stored_button(device.id, "1").action_config.light_ids == [old_light.id]

    # The owner re-binds that button to a control group holding another light.
    assert {:ok, device} =
             Picos.save_control_group(device, %{
               "name" => "New",
               "group_ids" => [],
               "light_ids" => [new_light.id]
             })

    [control_group] = Picos.control_groups(device)

    assert {:ok, rebound} =
             Picos.assign_button_binding(device, "1", %{
               "action" => "on",
               "target_kind" => "control_groups",
               "target_ids" => [control_group["id"]]
             })

    # Control: the page describes the new binding.
    assert Picos.button_binding_summary(rebound, device) == "Turn On New"

    assert :handled = Picos.handle_button_press(bridge.id, "1")

    assert {DesiredState.get(:light, new_light.id)[:power],
            DesiredState.get(:light, old_light.id)[:power]} == {:on, nil},
           "expected {new_light, old_light} power {:on, nil}; stored action_config is " <>
             inspect(stored_button(device.id, "1").action_config)
  end

  test "a Pico's configuration can be cleared after its auto-detected Area was deleted" do
    bridge = insert_caseta_bridge(%{host: "10.0.0.63"})
    area = Repo.insert!(%Area{name: "Kitchen"})
    dimmer = insert_light(bridge, area, "Kitchen Dimmer", "42")

    assert {:ok, [device]} = Picos.sync_bridge_picos(bridge, raw_snapshot())
    assert Picos.auto_detected_area_id(device) == area.id

    assert {:ok, _device} =
             Picos.save_control_group(device, %{
               "name" => "Overhead",
               "group_ids" => [],
               "light_ids" => [dimmer.id]
             })

    assert {:ok, _deleted} = Areas.delete_area(area)

    # Control: the delete nilified the Pico's Area and left the Pico configured.
    device = Picos.get_device(device.id)
    assert %PicoDevice{area_id: nil} = device
    assert Picos.configured?(device)

    assert {:ok, cleared} = Picos.clear_device_config(device)
    assert cleared.area_id == nil
    assert Picos.control_groups(cleared) == []
  end

  test "a Pico sync that adds buttons asks the running LEAP stream to subscribe them" do
    bridge = insert_caseta_bridge(%{host: "127.0.0.1"})
    bridge_id = bridge.id
    area = Repo.insert!(%Area{name: "Kitchen"})
    _dimmer = insert_light(bridge, area, "Kitchen Dimmer", "42")
    observe_runtime_refresh_requests!()

    # Control: both entry points to the stream refresh are observable here.
    DomainEvents.bridge_import_applied(bridge_id)
    assert_receive {:import_refresh_ran, ^bridge_id}, 1_000

    direct = Task.async(fn -> GenericEventStream.refresh(CasetaEventStream, bridge_id) end)
    assert_receive {:"$gen_call", from, {:refresh, ^bridge_id}}, 1_000
    GenServer.reply(from, :ok)
    assert Task.await(direct) == :ok

    # The owner pairs a Pico and presses "Sync Picos". The page runs the sync in
    # a task (`start_async`), so this does too.
    sync = Task.async(fn -> Picos.sync_bridge_picos(bridge, raw_snapshot()) end)

    refresh_requested? =
      receive do
        {:import_refresh_ran, ^bridge_id} ->
          true

        {:"$gen_call", from, {:refresh, ^bridge_id}} ->
          GenServer.reply(from, :ok)
          true
      after
        1_000 -> false
      end

    assert {:ok, [device]} = Task.await(sync)
    assert Enum.map(device.buttons, & &1.source_id) == ~w(1 2 3 4 5)

    assert refresh_requested?,
           "five new Pico buttons were committed, but nothing asked the Caseta stream to " <>
             "refresh, so the open LEAP connection never subscribes /button/<id>/status/event"
  end
end
