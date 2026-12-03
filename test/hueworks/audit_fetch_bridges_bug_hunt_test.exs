defmodule Hueworks.AuditFetchBridgesBugHuntTest do
  @moduledoc """
  Open findings from the audit of the bug-hunt fixes, for import fetch, connection tests,
  bridge records, and seeds. Every tagged test here is expected to fail until its finding
  is fixed.

      mix test test/hueworks/audit_fetch_bridges_bug_hunt_test.exs --only bug_hunt

  The Caseta cases drive the real `Hueworks.Import.Fetch.Caseta` fetcher, which has no seam
  for its socket and a fixed LEAP port (`CasetaLeap` @bridge_port 8081). They bind a TLS
  listener on 127.0.0.1:8081 with key material generated at run time, as
  `picos_bug_hunt_test.exs` does. Nothing leaves localhost. Seed files, credential files,
  keys, and tokens are synthetic and live in the system temp directory.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.{BridgeSeeds, Bridges, ConnectionTest, Picos, Scenes}
  alias Hueworks.Control.{CircadianPoller, Executor, HueBridge}
  alias Hueworks.Control.State, as: PhysicalState
  alias Hueworks.HomeAssistant.TokenProvider
  alias Hueworks.Import.Pipeline
  alias Hueworks.Schemas.{Area, Bridge, Light}

  @leap_port 8081

  # -- Caseta import and Pico sync -------------------------------------------------------

  # Today the import fails with "Caseta at 127.0.0.1 answered /button without a Buttons
  # list." A LEAP bridge with no button devices answers `/button` with a successful status
  # and no Body. That shape is from the reference LEAP client and from this repo's own LEAP
  # code, which treats a 2xx reply with no Body as success; it is not from a capture.
  @tag capture_log: true
  test "a Caseta bridge with no Picos imports" do
    leap = start_leap_listener!()
    bridge = insert_caseta_bridge!(leap.credentials)

    import = fn script ->
      answer_one_leap_connection(leap, script)
      Pipeline.fetch_raw(bridge)
    end

    # Control: an explicit empty Buttons list imports the dimmer and no Pico.
    assert {:ok, %{lights: [%{zone_id: "42"}], pico_buttons: []}} =
             import.(%{
               "/device" => leap_devices(),
               "/button" => leap_reply("/button", "200 OK", %{"Buttons" => []})
             })

    # Controls (BH-PIC-1): a dropped read and a refused read are still failures, and so is
    # a `/device` reply with no Devices list. The bridge is itself a device, so that list
    # is never legitimately absent.
    assert {:error, _dropped} = import.(%{"/device" => leap_devices(), "/button" => :close})

    assert {:error, _refused} =
             import.(%{
               "/device" => leap_devices(),
               "/button" => leap_reply("/button", "503 ServiceUnavailable", nil)
             })

    assert {:error, _no_devices} =
             import.(%{"/device" => leap_reply("/device", "204 NoContent", nil)})

    results =
      for status <- ["204 NoContent", "200 OK"], into: %{} do
        {status,
         import.(%{"/device" => leap_devices(), "/button" => leap_reply("/button", status, nil)})}
      end

    assert Enum.all?(results, fn {_status, result} ->
             match?({:ok, %{lights: [%{zone_id: "42"}], pico_buttons: []}}, result)
           end),
           "a 2xx /button reply with no Body means the bridge has no buttons, but the " <>
             "import answered: #{inspect(results)}"
  end

  # Today "Sync Picos" on the same bridge returns the same error, so the Pico page shows a
  # failure on every press. `Picos.sync_bridge_picos/1` uses the fetcher the import uses.
  @tag capture_log: true
  test "Sync Picos succeeds on a Caseta bridge with no Picos" do
    leap = start_leap_listener!()
    bridge = insert_caseta_bridge!(leap.credentials)

    sync = fn script ->
      answer_one_leap_connection(leap, script)
      Picos.sync_bridge_picos(bridge)
    end

    # Control: an explicit empty Buttons list syncs to no Picos.
    assert {:ok, []} =
             sync.(%{
               "/device" => leap_devices(),
               "/button" => leap_reply("/button", "200 OK", %{"Buttons" => []})
             })

    # Control (BH-PIC-1): a read that drops is still a failure.
    assert {:error, _dropped} = sync.(%{"/device" => leap_devices(), "/button" => :close})

    result =
      sync.(%{
        "/device" => leap_devices(),
        "/button" => leap_reply("/button", "204 NoContent", nil)
      })

    assert result == {:ok, []},
           "a 2xx /button reply with no Body means the bridge has no Picos, but the sync " <>
             "answered: #{inspect(result)}"
  end

  # Today the message ends with "Details: :closed". The reason is `inspect/1` of the read
  # error (`:closed`, `:timeout`, `{:ssl_send, reason}`), put into the text the import page
  # and the Pico page show.
  @tag capture_log: true
  test "a dropped Caseta read is reported without an Elixir term" do
    leap = start_leap_listener!()
    bridge = insert_caseta_bridge!(leap.credentials)

    messages =
      for {read, script} <- [
            {"/device", %{"/device" => :close}},
            {"/button", %{"/device" => leap_devices(), "/button" => :close}}
          ],
          into: %{} do
        answer_one_leap_connection(leap, script)
        assert {:error, message} = Pipeline.fetch_raw(bridge)
        {read, message}
      end

    # Control: each message is a sentence naming the bridge address and the read.
    for {read, message} <- messages do
      assert message =~ "127.0.0.1"
      assert message =~ read
    end

    with_term = for {read, message} <- messages, message =~ ~r/:closed|\{:|Details: :/, do: read

    assert with_term == [],
           "messages that still carry an Elixir term: #{inspect(Map.take(messages, with_term))}"
  end

  # Today a reply with no `StatusCode` is reported as "with LEAP status nil". The status is
  # put into the message through `inspect/1` as well.
  test "a Caseta reply with no status is reported without an Elixir term" do
    leap = start_leap_listener!()
    bridge = insert_caseta_bridge!(leap.credentials)

    # Control: a refused read names the status the bridge gave.
    answer_one_leap_connection(leap, %{
      "/device" => leap_reply("/device", "503 ServiceUnavailable", nil)
    })

    assert {:error, refused} = Pipeline.fetch_raw(bridge)
    assert refused =~ "503 ServiceUnavailable"

    no_status =
      "/device"
      |> leap_reply("200 OK", %{"Devices" => []})
      |> Map.update!("Header", &Map.delete(&1, "StatusCode"))

    answer_one_leap_connection(leap, %{"/device" => no_status})
    assert {:error, message} = Pipeline.fetch_raw(bridge)

    refute message =~ "nil", "the message carries an Elixir term: #{message}"
  end

  # -- Hue connection test ---------------------------------------------------------------

  defmodule HueReplies do
    @moduledoc false
    # Every reply is HTTP 200; the "API key" in the URL picks the body.

    @public_config %{
      "name" => "Philips hue",
      "bridgeid" => "001788FFFE111111",
      "mac" => "00:17:88:11:11:11",
      "modelid" => "BSB002",
      "apiversion" => "1.65.0",
      "swversion" => "1965111030"
    }

    @full_config Map.merge(@public_config, %{
                   "ipaddress" => "192.0.2.10",
                   "linkbutton" => false,
                   "whitelist" => %{"paired-key" => %{"name" => "hueworks#test"}}
                 })

    def get(url, _headers, _opts) do
      ["api", key, "config"] =
        url |> URI.parse() |> Map.fetch!(:path) |> String.split("/", trim: true)

      {:ok, %HTTPoison.Response{status_code: 200, body: body(key)}}
    end

    defp body("paired-key"), do: Jason.encode!(@full_config)
    defp body("paired-key-unnamed"), do: Jason.encode!(Map.put(@full_config, "name", ""))
    defp body("unknown-key"), do: Jason.encode!(@public_config)
    defp body("html-page"), do: "<html><body>Router login</body></html>"
    defp body("json-string"), do: ~s("ok")
    defp body("json-number"), do: "200"
    defp body("json-null"), do: "null"
    defp body("empty-body"), do: ""
  end

  # Today each of these replies passes the Test with `:ok`, the bridge is saved under the
  # default name, and the import then fails. Another web server on the address (a router,
  # a NAS, a different hub) answers any path with 200 and its own page. The Home Assistant
  # test already refuses such a reply (BH-IMPF-10).
  test "the Hue connection test fails for a 200 reply that is not the bridge's configuration" do
    test = fn key -> ConnectionTest.Hue.test("192.0.2.10", key, http: __MODULE__.HueReplies) end

    # Controls: the full configuration passes, with or without a bridge name, and the short
    # public configuration is still a rejected key (BH-IMPF-2).
    assert {:ok, %{name: "Philips hue", external_id: "001788fffe111111"}} = test.("paired-key")
    assert :ok = test.("paired-key-unnamed")
    assert {:error, rejected} = test.("unknown-key")
    assert rejected =~ "rejected the API key"

    results =
      for key <- ~w(html-page json-string json-number json-null empty-body), into: %{} do
        {key, test.(key)}
      end

    # Each must be an error, and not the rejected-key one: a reply that is not a Hue
    # bridge's says nothing about the key.
    wrong =
      Map.reject(results, fn
        {_key, {:error, message}} when is_binary(message) ->
          not String.contains?(message, "rejected the API key")

        {_key, _result} ->
          false
      end)

    assert wrong == %{},
           "200 replies that are not a Hue configuration and were not refused as such: " <>
             inspect(wrong)
  end

  # -- Bridge delete ---------------------------------------------------------------------

  # Today deleting one bridge removes every file it names inside the credentials folder,
  # including a file another bridge row names too, and that bridge can no longer connect.
  # Rows that share a file come from a seed (two entries naming one private key, or one
  # bridge seeded under an address and under a name) or from a hand-edited row; bridges
  # added on the page get file names of their own.
  test "deleting a bridge keeps credential files another bridge still names" do
    {base, root} = use_credentials_root!()
    stored = Path.join(root, "caseta")

    # Control (BH-IMPB-7): the files of a bridge nobody else names are deleted.
    own = write_credential_files!(stored, "own")
    assert {:ok, _deleted} = Bridges.delete_bridge(insert_caseta_bridge!(own, "192.0.2.91"))
    assert Enum.filter(Map.values(own), &File.exists?/1) == []

    # Controls (BH-IMPB-7): a stored path that climbs out of the folder, and a sibling
    # folder whose name starts with the folder's name, are left alone.
    outside = write_credential_files!(Path.join(base, "elsewhere"), "outside")

    climbing =
      Map.new(outside, fn {slot, path} ->
        {slot, Path.join([stored, "..", "..", "elsewhere", Path.basename(path)])}
      end)

    sibling = write_credential_files!(Path.join(base, "credentials-old"), "sibling")
    assert {:ok, _deleted} = Bridges.delete_bridge(insert_caseta_bridge!(climbing, "192.0.2.92"))
    assert {:ok, _deleted} = Bridges.delete_bridge(insert_caseta_bridge!(sibling, "192.0.2.93"))
    assert Enum.all?(Map.values(outside) ++ Map.values(sibling), &File.exists?/1)

    # Two bridges with a certificate each, one private key, and one CA file. The second
    # row spells the CA file's path another way.
    shared_key = Path.join(stored, "shared-key.pem")
    shared_ca = Path.join(stored, "shared-ca.pem")
    first_cert = Path.join(stored, "first-cert.pem")
    second_cert = Path.join(stored, "second-cert.pem")
    Enum.each([shared_key, shared_ca, first_cert, second_cert], &File.write!(&1, "synthetic"))

    doomed =
      insert_caseta_bridge!(
        %{"cert_path" => first_cert, "key_path" => shared_key, "cacert_path" => shared_ca},
        "192.0.2.94"
      )

    _kept =
      insert_caseta_bridge!(
        %{
          "cert_path" => second_cert,
          "key_path" => shared_key,
          "cacert_path" => Path.join([stored, "..", "caseta", "shared-ca.pem"])
        },
        "caseta-two.test"
      )

    assert {:ok, _deleted} = Bridges.delete_bridge(doomed)

    # Control: the deleted bridge's own certificate is gone and the other bridge's stays.
    refute File.exists?(first_cert)
    assert File.exists?(second_cert)

    removed = Enum.reject([shared_key, shared_ca], &File.exists?/1)

    assert removed == [],
           "files the remaining bridge still names were deleted: " <>
             inspect(Enum.map(removed, &Path.basename/1))
  end

  # -- Seeds -----------------------------------------------------------------------------

  # Today an entry whose `token` is "" or null sets `auth_type` to "manual" and clears the
  # stored sign-in, so the bridge is left with no credential (`:missing_token`). Before
  # BH-IMPB-8's fix such an entry left the sign-in alone. The guard looks for the key, not
  # for a token.
  test "a seed entry with no token to state leaves a working Home Assistant sign-in alone" do
    reseed = fn host, credentials ->
      bridge = insert_signed_in_home_assistant!(host)
      assert TokenProvider.token_for(bridge.id) == {:ok, "synthetic-access"}

      # The result is not asserted: refusing the entry also leaves the sign-in alone.
      _ = BridgeSeeds.seed_from_file(seed_file!([home_assistant_entry(host, credentials)]))
      TokenProvider.token_for(bridge.id)
    end

    # Control (BH-IMPB-8): a stated token replaces the sign-in.
    assert reseed.("192.0.2.95:8123", %{"token" => "synthetic-manual"}) ==
             {:ok, "synthetic-manual"}

    # Control: an entry with no `token` key does not touch the sign-in.
    assert reseed.("192.0.2.96:8123", %{"auth_type" => "manual"}) == {:ok, "synthetic-access"}

    after_reseed = %{
      blank: reseed.("192.0.2.97:8123", %{"token" => ""}),
      null: reseed.("192.0.2.98:8123", %{"token" => nil})
    }

    assert after_reseed == %{blank: {:ok, "synthetic-access"}, null: {:ok, "synthetic-access"}},
           "the sign-in after a re-seed whose token is blank or null: #{inspect(after_reseed)}"
  end

  # Today the token is stored and `auth_type` reads "manual", but the refresh token is
  # kept, and the token provider treats any bridge with a refresh token as signed in, so it
  # goes on answering with the old access token. Only an entry with `token` and no
  # `auth_type` clears the sign-in.
  test "a seeded token stated together with auth_type manual becomes the credential in use" do
    host = "192.0.2.99:8123"
    bridge = insert_signed_in_home_assistant!(host)

    entry = home_assistant_entry(host, %{"token" => "synthetic-manual", "auth_type" => "manual"})
    assert {:ok, 1} = BridgeSeeds.seed_from_file(seed_file!([entry]))

    # Control: the seeded token and type were stored.
    reseeded = Repo.get!(Bridge, bridge.id)
    assert reseeded.credentials.token == "synthetic-manual"
    assert reseeded.credentials.auth_type == "manual"

    assert TokenProvider.token_for(bridge.id) == {:ok, "synthetic-manual"}
  end

  # -- Disabled bridge -------------------------------------------------------------------

  # Today a light on a disabled bridge is planned like any other and its command is
  # refused at dispatch, which logs one `executor_dispatch_rejected` warning. Nothing
  # observes a disabled bridge, so the light never matches its desired state and every
  # circadian tick plans, refuses, and logs it again, for as long as a scene covers it.
  @tag capture_log: true
  test "lights on a disabled bridge are left out of planning" do
    area = Repo.insert!(%Area{name: "Studio", metadata: %{}})
    enabled = insert_hue_bridge!("192.0.2.101", true)
    disabled = insert_hue_bridge!("192.0.2.102", false)
    lamp = insert_hue_light!(enabled, area, "Lamp")
    blind = insert_hue_light!(disabled, area, "Blind lamp")

    # Control (BH-IMPB-6): the loader refuses the disabled bridge and resolves the other.
    assert {:error, :bridge_disabled} = HueBridge.credentials_for(%{bridge_id: disabled.id})
    assert {:ok, _host, "synthetic"} = HueBridge.credentials_for(%{bridge_id: enabled.id})

    # The executor's dispatch stands in for the bridges: it reports each command it is
    # handed and answers what the real loader answers, so nothing opens a socket. A command
    # the enabled bridge accepts is echoed into the physical state, as its event stream
    # would report it.
    parent = self()

    dispatch = fn action ->
      send(parent, {:dispatched, action.bridge_id})

      case HueBridge.credentials_for(%{bridge_id: action.bridge_id}) do
        {:ok, _host, _api_key} ->
          if action.type == :light, do: PhysicalState.put(:light, action.id, action.desired)
          :ok

        {:error, _reason} = error ->
          error
      end
    end

    executor = :audit_impb11_executor

    start_supervised!(
      {Executor,
       name: executor, dispatch_fun: dispatch, max_retries: 0, bridge_rate_fun: fn _ -> 20 end}
    )

    use_executor!(executor)

    {:ok, state} =
      Scenes.create_manual_light_state("Audit Manual", %{
        "brightness" => "40",
        "temperature" => "3000"
      })

    {:ok, scene} = Scenes.create_scene(%{name: "Audit Scene", area_id: area.id})

    {:ok, _} =
      Scenes.replace_scene_components(scene, [
        %{name: "Both", light_ids: [lamp.id, blind.id], light_state_id: to_string(state.id)}
      ])

    now = DateTime.utc_now()

    steps = [
      activation: fn -> {:ok, _diff, _updated} = Scenes.activate_scene(scene, now: now) end,
      first_tick: fn -> :ok = CircadianPoller.run_tick(DateTime.add(now, 600, :second)) end,
      second_tick: fn -> :ok = CircadianPoller.run_tick(DateTime.add(now, 660, :second)) end
    ]

    commands =
      for {step, run} <- steps do
        run.()
        Executor.tick(executor, force: true)
        {step, dispatched_bridge_ids()}
      end

    # Controls: the enabled bridge's light is sent when the scene is activated, and once its
    # bridge has reported it, a tick has nothing to send it.
    assert enabled.id in commands[:activation]
    refute enabled.id in commands[:first_tick]
    refute enabled.id in commands[:second_tick]

    to_disabled =
      for {step, bridge_ids} <- commands, do: {step, Enum.count(bridge_ids, &(&1 == disabled.id))}

    assert to_disabled == [activation: 0, first_tick: 0, second_tick: 0],
           "commands planned for the disabled bridge at each step: #{inspect(to_disabled)}"
  end

  # -- Helpers ---------------------------------------------------------------------------

  # A TLS listener on the LEAP port, a client certificate the fetcher can load, and a task
  # supervisor for the connections it answers.
  defp start_leap_listener! do
    dir =
      Path.join(System.tmp_dir!(), "hueworks-audit-leap-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    # Elliptic-curve keys: generating them takes milliseconds.
    chain = [digest: :sha256, key: {:namedCurve, :secp256r1}]

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: chain, intermediates: [], peer: chain},
        client_chain: %{root: chain, intermediates: [], peer: chain}
      })

    {key_type, key_der} = client[:key]
    write_pem!(dir, "client.crt", [{:Certificate, client[:cert], :not_encrypted}])
    write_pem!(dir, "client.key", [{key_type, key_der, :not_encrypted}])
    write_pem!(dir, "ca.crt", Enum.map(client[:cacerts], &{:Certificate, &1, :not_encrypted}))

    listen =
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

    tasks = start_supervised!({Task.Supervisor, []})

    on_exit(fn ->
      :ssl.close(listen)
      File.rm_rf!(dir)
    end)

    %{
      listen: listen,
      tasks: tasks,
      credentials: %{
        "cert_path" => Path.join(dir, "client.crt"),
        "key_path" => Path.join(dir, "client.key"),
        "cacert_path" => Path.join(dir, "ca.crt")
      }
    }
  end

  defp write_pem!(dir, name, entries) do
    File.write!(Path.join(dir, name), :public_key.pem_encode(entries))
  end

  # Answers exactly one LEAP connection. `script` maps a request URL to a reply map, or to
  # `:close` to drop the connection instead of answering. A URL it does not name is dropped
  # too.
  defp answer_one_leap_connection(%{listen: listen, tasks: tasks}, script) do
    {:ok, _pid} =
      Task.Supervisor.start_child(tasks, fn ->
        with {:ok, socket} <- :ssl.transport_accept(listen, 5_000),
             {:ok, socket} <- :ssl.handshake(socket, 5_000) do
          leap_loop(socket, script)
        end
      end)

    :ok
  end

  defp leap_loop(socket, script) do
    with {:ok, line} <- :ssl.recv(socket, 0, 5_000),
         {:ok, %{"Header" => %{"Url" => url}}} <- Jason.decode(line),
         reply when is_map(reply) <- Map.get(script, url),
         :ok <- :ssl.send(socket, Jason.encode!(reply) <> "\r\n") do
      leap_loop(socket, script)
    else
      _ -> :ssl.close(socket)
    end
  end

  defp leap_reply(url, status, nil) do
    %{"CommuniqueType" => "ReadResponse", "Header" => %{"StatusCode" => status, "Url" => url}}
  end

  defp leap_reply(url, status, body) do
    url |> leap_reply(status, nil) |> Map.put("Body", body)
  end

  # The bridge itself and one dimmer (zone 42); no device has buttons.
  defp leap_devices do
    leap_reply("/device", "200 OK", %{
      "Devices" => [
        %{
          "href" => "/device/1",
          "Name" => "Smart Bridge",
          "FullyQualifiedName" => ["Smart Bridge"],
          "DeviceType" => "SmartBridge"
        },
        %{
          "href" => "/device/5",
          "Name" => "Dimmer",
          "FullyQualifiedName" => ["Kitchen", "Dimmer"],
          "LocalZones" => [%{"href" => "/zone/42"}],
          "AssociatedArea" => %{"href" => "/area/100"}
        }
      ]
    })
  end

  defp insert_caseta_bridge!(credentials, host \\ "127.0.0.1") do
    insert_bridge!(%{
      type: :caseta,
      name: "Caseta #{host}",
      host: host,
      credentials: credentials,
      enabled: true,
      import_complete: true
    })
  end

  # Points `Hueworks.Credentials.root_path/0` at a temporary folder for the test.
  defp use_credentials_root! do
    base =
      Path.join(
        System.tmp_dir!(),
        "hueworks-audit-credentials-#{System.unique_integer([:positive])}"
      )

    root = Path.join(base, "credentials")
    File.mkdir_p!(Path.join(root, "caseta"))

    previous = Application.get_env(:hueworks, :credentials_root)
    Application.put_env(:hueworks, :credentials_root, root)

    on_exit(fn ->
      restore_app_env(:hueworks, :credentials_root, previous)
      File.rm_rf(base)
    end)

    {base, root}
  end

  defp write_credential_files!(dir, prefix) do
    File.mkdir_p!(dir)

    for {slot, name} <- [{"cert_path", "cert"}, {"key_path", "key"}, {"cacert_path", "ca"}],
        into: %{} do
      path = Path.join(dir, "#{prefix}-#{name}.pem")
      File.write!(path, "synthetic")
      {slot, path}
    end
  end

  defp seed_file!(bridges) do
    dir =
      Path.join(System.tmp_dir!(), "hueworks-audit-seed-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    path = Path.join(dir, "seed.json")
    File.write!(path, Jason.encode!(%{"bridges" => bridges}))
    path
  end

  defp home_assistant_entry(host, credentials) do
    %{"type" => "ha", "name" => "Home Assistant", "host" => host, "credentials" => credentials}
  end

  # A Home Assistant bridge connected by browser sign-in, with an access token that has
  # not expired.
  defp insert_signed_in_home_assistant!(host) do
    insert_bridge!(%{
      type: :ha,
      name: "Home Assistant",
      host: host,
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
  end

  defp insert_hue_bridge!(host, enabled) do
    insert_bridge!(%{
      type: :hue,
      name: "Hue #{host}",
      host: host,
      credentials: %{"api_key" => "synthetic"},
      enabled: enabled
    })
  end

  defp insert_hue_light!(bridge, area, name) do
    Repo.insert!(%Light{
      name: name,
      source: :hue,
      source_id: name,
      bridge_id: bridge.id,
      area_id: area.id,
      enabled: true
    })
  end

  # Routes `Executor.enqueue/2` to the test's executor for the length of the test.
  defp use_executor!(server) do
    previous_enabled = Application.get_env(:hueworks, :control_executor_enabled)
    previous_server = Application.get_env(:hueworks, :control_executor_server)
    Application.put_env(:hueworks, :control_executor_enabled, true)
    Application.put_env(:hueworks, :control_executor_server, server)

    on_exit(fn ->
      restore_app_env(:hueworks, :control_executor_enabled, previous_enabled)
      restore_app_env(:hueworks, :control_executor_server, previous_server)
    end)
  end

  defp dispatched_bridge_ids(acc \\ []) do
    receive do
      {:dispatched, bridge_id} -> dispatched_bridge_ids([bridge_id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
