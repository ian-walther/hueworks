defmodule Hueworks.Control.CasetaDispatchTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Control.{
    BridgeCredentialsCache,
    CasetaClient,
    DesiredState,
    DispatchReceipt,
    Executor,
    Light,
    Operation,
    Planner,
    State,
    TransitionPolicy
  }

  alias Hueworks.Repo
  alias Hueworks.Schemas.Area
  alias Hueworks.Schemas.Light, as: LightSchema

  setup do
    previous_ssl = Application.get_env(:hueworks, :caseta_client_ssl_module)
    previous_receiver = Application.get_env(:hueworks, :caseta_test_receiver)
    Application.put_env(:hueworks, :caseta_client_ssl_module, __MODULE__.SSLStub)
    Application.put_env(:hueworks, :caseta_test_receiver, self())

    on_exit(fn ->
      restore_app_env(:hueworks, :caseta_client_ssl_module, previous_ssl)
      restore_app_env(:hueworks, :caseta_test_receiver, previous_receiver)
    end)

    area = Repo.insert!(%Area{name: "Powder Room"})

    bridge =
      insert_bridge!(%{
        type: :caseta,
        name: "Caseta",
        host: "127.0.0.1",
        credentials: %{
          "cert_path" => "/nonexistent/client.crt",
          "key_path" => "/nonexistent/client.key",
          "cacert_path" => "/nonexistent/caseta.crt"
        },
        enabled: true
      })

    light =
      Repo.insert!(%LightSchema{
        name: "Vanity Lights",
        source: :caseta,
        source_id: "22",
        bridge_id: bridge.id,
        area_id: area.id,
        metadata: %{"type" => "WallDimmer", "model" => "PD-6WCL"}
      })

    on_exit(fn -> CasetaClient.stop(bridge.id) end)
    %{area: area, light: light}
  end

  test "successive zone commands reuse the connection but not the request tag", %{light: light} do
    for zone <- ["22", "25"] do
      assert {:ok, _} = Light.dispatch_state(%{light | source_id: zone}, %{power: :on})
    end

    assert_received :caseta_connected
    refute_received :caseta_connected
    assert_received {:caseta_request, %{"Header" => %{"ClientTag" => first}}}
    assert_received {:caseta_request, %{"Header" => %{"ClientTag" => second}}}
    assert first != second
  end

  test "invalidating bridge credentials retires the active socket before another dispatch", %{
    light: light
  } do
    assert {:ok, _} = Light.dispatch_state(light, %{power: :on})
    assert_received :caseta_connected
    BridgeCredentialsCache.invalidate(:caseta, light.bridge_id)
    assert_receive :caseta_closed
    assert {:ok, _} = Light.dispatch_state(light, %{power: :off})
    assert_received :caseta_connected
  end

  test "three-zone Off reuses a warm connection, respects pacing, and settles without repeats", %{
    area: area,
    light: vanity
  } do
    previous = Application.get_env(:hueworks, :control_executor_enabled)
    Application.put_env(:hueworks, :control_executor_enabled, true)
    on_exit(fn -> restore_app_env(:hueworks, :control_executor_enabled, previous) end)

    lights =
      for zone <- ["25", "26", "29"] do
        Repo.insert!(%LightSchema{
          name: "Zone #{zone}",
          source: :caseta,
          source_id: zone,
          bridge_id: vanity.bridge_id,
          area_id: area.id,
          metadata: vanity.metadata,
          enabled: true
        })
      end

    diff =
      Map.new(lights, fn light ->
        DesiredState.put(:light, light.id, %{power: :off})
        State.put(:light, light.id, %{power: :on, brightness: 54})
        {{:light, light.id}, %{power: :off}}
      end)

    clock = start_supervised!({Agent, fn -> 0 end})

    executor =
      start_supervised!({Executor, name: nil, now_fn: fn _ -> Agent.get(clock, & &1) end})

    trace_id = "caseta-#{System.unique_integer([:positive])}"

    operation =
      Operation.new(
        origin: :scene_activation,
        transition_policy: TransitionPolicy.new(1_000, :none)
      )

    plan = Planner.plan_area(area.id, diff, operation: operation)
    assert :ok = CasetaClient.warm(vanity.bridge_id)
    assert_receive :caseta_connected

    assert :ok =
             Executor.enqueue(Enum.map(plan, &Map.put(&1, :trace_id, trace_id)), server: executor)

    for at <- [0, 125, 250] do
      Agent.update(clock, fn _ -> at end)
      Executor.tick(executor)

      assert %{"DimmedLevelParameters" => %{"Level" => 0, "FadeTime" => "00:00:01"}} =
               received_command()

      refute_received {:caseta_request, _}

      if at < 250 do
        Agent.update(clock, fn _ -> at + 124 end)
        assert %{had_work: false} = Executor.tick(executor)
      end
    end

    for light <- lights, do: State.put(:light, light.id, %{power: :off})
    entries = :sys.get_state(executor).settlements
    assert map_size(entries) == 3
    Agent.update(clock, fn _ -> 1_250 end)
    for {_, entry} <- entries, do: send(executor, {:verify_settlement, entry.dispatch_id})
    assert %{settlements: 0} = Executor.stats(executor)
    assert %{had_work: false, has_pending: false} = Executor.tick(executor, force: true)
    refute_received :caseta_connected
    refute_received {:caseta_request, _}

    events = Hueworks.Api.traces(trace_id: trace_id).events
    finished = Enum.filter(events, &(&1.stage == "dispatch_finished"))
    assert length(finished) == 3

    for event <- finished do
      assert event.result == "ok"
      assert event.connection_ms == 0
      assert is_integer(event.request_ms)
    end

    assert Enum.count(events, &(&1.stage == "converged")) == 3
  end

  test "sends an explicit Caseta dimmer fade and reports the encoded duration", %{light: light} do
    receipt = Light.dispatch_state(light, %{power: :on, brightness: 40}, %{transition_ms: 3_750})

    assert_receive {:caseta_request,
                    %{
                      "CommuniqueType" => "CreateRequest",
                      "Header" => %{"Url" => "/zone/22/commandprocessor"},
                      "Body" => %{
                        "Command" => %{
                          "CommandType" => "GoToDimmedLevel",
                          "DimmedLevelParameters" => %{"Level" => 40, "FadeTime" => "00:00:04"}
                        }
                      }
                    }}

    assert {:ok, %DispatchReceipt{effective_transition_ms: 4_000}} = receipt
  end

  test "power-on without brightness fades to full and power-off fades to zero", %{light: light} do
    for {desired, level} <- [{%{power: :on}, 100}, {%{power: :off, brightness: 60}, 0}] do
      assert {:ok, %DispatchReceipt{effective_transition_ms: 1_000}} =
               Light.dispatch_state(light, desired, transition_ms: 1_000)

      assert received_command() == %{
               "CommandType" => "GoToDimmedLevel",
               "DimmedLevelParameters" => %{"Level" => level, "FadeTime" => "00:00:01"}
             }
    end
  end

  test "brightness-only fades round across minute boundaries", %{light: light} do
    assert {:ok, %DispatchReceipt{effective_transition_ms: 60_000}} =
             Light.dispatch_state(light, %{brightness: 48.7}, %{transition_ms: 59_500})

    assert received_command() == %{
             "CommandType" => "GoToDimmedLevel",
             "DimmedLevelParameters" => %{"Level" => 49, "FadeTime" => "00:01:00"}
           }
  end

  test "missing and zero durations use the ordinary level command", %{light: light} do
    for opts <- [%{}, %{transition_ms: 0}] do
      assert {:ok, %DispatchReceipt{effective_transition_ms: 0}} =
               Light.dispatch_state(light, %{brightness: 35}, opts)

      assert received_command() == %{
               "CommandType" => "GoToLevel",
               "Parameter" => [%{"Type" => "Level", "Value" => 35}]
             }
    end
  end

  test "positive fades round to whole seconds with a one-second minimum", %{light: light} do
    for {requested_ms, seconds} <- [{1, 1}, {500, 1}, {999, 1}, {1_499, 1}, {1_500, 2}] do
      encoded_ms = seconds * 1_000

      assert {:ok, %DispatchReceipt{effective_transition_ms: ^encoded_ms}} =
               Light.dispatch_state(light, %{brightness: 35}, %{transition_ms: requested_ms})

      assert received_command() == %{
               "CommandType" => "GoToDimmedLevel",
               "DimmedLevelParameters" => %{"Level" => 35, "FadeTime" => "00:00:0#{seconds}"}
             }
    end
  end

  test "switches keep binary levels even when a fade is requested", %{light: light} do
    switch = %{light | metadata: %{"type" => "WallSwitch"}}

    for {brightness, level} <- [{30, 100}, {0, 0}] do
      assert {:ok, %DispatchReceipt{effective_transition_ms: 0}} =
               Light.dispatch_state(switch, %{brightness: brightness}, %{transition_ms: 3_000})

      assert received_command() == %{
               "CommandType" => "GoToLevel",
               "Parameter" => [%{"Type" => "Level", "Value" => level}]
             }
    end
  end

  test "fades require a recognized LEAP dimmer type", %{light: light} do
    for type <- [nil, "UnknownDimmer", "CasetaFanSpeedController", "WhiteTune"] do
      light = %{light | metadata: %{"type" => type}}

      assert {:ok, %DispatchReceipt{effective_transition_ms: 0}} =
               Light.dispatch_state(light, %{power: :on}, %{transition_ms: 3_000})

      assert received_command() == %{
               "CommandType" => "GoToLevel",
               "Parameter" => [%{"Type" => "Level", "Value" => 100}]
             }
    end
  end

  test "a rejected fade returns the bridge error without sending a fallback", %{light: light} do
    Application.put_env(:hueworks, :caseta_response_status, "400 Bad Request")
    on_exit(fn -> Application.delete_env(:hueworks, :caseta_response_status) end)

    assert {:error, {:caseta_rejected, "400"}} =
             Light.dispatch_state(light, %{power: :off}, %{transition_ms: 3_000})

    assert %{"CommandType" => "GoToDimmedLevel"} = received_command()
    refute_received {:caseta_request, _payload}
  end

  @tag capture_log: true
  test "executor drops a refused fade but retries temporary LEAP failures", %{light: light} do
    previous = Application.get_env(:hueworks, :control_executor_enabled)
    Application.put_env(:hueworks, :control_executor_enabled, true)

    on_exit(fn ->
      restore_app_env(:hueworks, :control_executor_enabled, previous)
      Application.delete_env(:hueworks, :caseta_response_status)
    end)

    action = %{
      type: :light,
      id: light.id,
      bridge_id: light.bridge_id,
      desired: %{power: :off},
      apply_opts: %{transition_ms: 3_000},
      not_before: 1_000
    }

    for {status, pending?} <- [
          {"400 Bad Request", false},
          {"404 Not Found", false},
          {"408 Request Timeout", true},
          {"429 Too Many Requests", true},
          {"503 Service Unavailable", true}
        ] do
      Application.put_env(:hueworks, :caseta_response_status, status)

      executor =
        start_supervised!({Executor, name: nil, now_fn: fn _ -> 0 end}, id: status)

      :ok = Executor.enqueue([action], server: executor)
      assert %{had_work: true, has_pending: ^pending?} = Executor.tick(executor, force: true)
      assert %{"CommandType" => "GoToDimmedLevel"} = received_command()
    end
  end

  test "executor waits for a scaled presence fade rounded up to one second", %{
    area: area,
    light: light
  } do
    previous_enabled = Application.get_env(:hueworks, :control_executor_enabled)
    Application.put_env(:hueworks, :control_executor_enabled, true)
    on_exit(fn -> restore_app_env(:hueworks, :control_executor_enabled, previous_enabled) end)

    clock = start_supervised!({Agent, fn -> 0 end})

    executor =
      start_supervised!(
        {Executor,
         name: :executor_caseta_fade, now_fn: fn :millisecond -> Agent.get(clock, & &1) end}
      )

    desired = %{power: :on, brightness: 50}
    DesiredState.put(:light, light.id, desired)
    State.put(:light, light.id, %{power: :off, brightness: 1})

    operation =
      Operation.new(
        origin: :presence,
        transition_policy: TransitionPolicy.new(500, :brightness_delta)
      )

    plan = Planner.plan_area(area.id, %{{:light, light.id} => desired}, operation: operation)
    assert [%{apply_opts: %{transition_ms: 250}}] = plan
    assert :ok = Executor.enqueue(plan, server: executor)
    Executor.tick(executor, force: true)

    assert received_command() == %{
             "CommandType" => "GoToDimmedLevel",
             "DimmedLevelParameters" => %{"Level" => 50, "FadeTime" => "00:00:01"}
           }

    assert %{settle_at: 1_000, dispatch_id: dispatch_id} =
             :sys.get_state(executor).settlements[{:light, light.id}]

    State.put(:light, light.id, %{power: :on, brightness: 30})
    Agent.update(clock, fn _ -> 999 end)
    send(executor, {:verify_settlement, dispatch_id})

    assert Executor.stats(executor).settlements == 1
    assert %{had_work: false, has_pending: false} = Executor.tick(executor, force: true)
    refute_received {:caseta_request, _payload}

    State.put(:light, light.id, desired)
    Agent.update(clock, fn _ -> 1_000 end)
    send(executor, {:verify_settlement, dispatch_id})

    assert Executor.stats(executor).settlements == 0
    assert %{had_work: false, has_pending: false} = Executor.tick(executor, force: true)
    refute_received {:caseta_request, _payload}
  end

  test "empty desired state does not open a Caseta connection", %{light: light} do
    assert :ok = Light.dispatch_state(light, %{}, %{transition_ms: 3_000})
    refute_received :caseta_connected
  end

  defp received_command do
    assert_received {:caseta_request, %{"Body" => %{"Command" => command}}}
    command
  end

  defmodule SSLStub do
    def connect(_host, 8081, _opts, _timeout) do
      receiver = Application.fetch_env!(:hueworks, :caseta_test_receiver)
      Kernel.send(receiver, :caseta_connected)
      {:ok, receiver}
    end

    def send(receiver, request) do
      payload = Jason.decode!(request)
      Process.put(:caseta_headers, payload["Header"])
      Kernel.send(receiver, {:caseta_request, payload})
      :ok
    end

    def recv(_socket, 0, _timeout) do
      response = %{
        "CommuniqueType" => "CreateResponse",
        "Header" =>
          Map.put(
            Process.get(:caseta_headers),
            "StatusCode",
            Application.get_env(:hueworks, :caseta_response_status, "201 Created")
          )
      }

      {:ok, Jason.encode!(response) <> "\r\n"}
    end

    def close(receiver) do
      Kernel.send(receiver, :caseta_closed)
      :ok
    end
  end
end
