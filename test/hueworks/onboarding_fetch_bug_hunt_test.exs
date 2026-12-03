defmodule Hueworks.OnboardingFetchBugHuntTest do
  @moduledoc """
  Bug-hunt tests for the IMP-F chunk, second pass: the Home Assistant token provider, the
  Zigbee2MQTT and Caseta connection tests, the manual Home Assistant connection test, and
  connection-test messages.

  Nothing here leaves the machine. HTTP peers are loopback listeners started by the test or
  stub modules, the MQTT "broker" is a closed loopback port, and TLS is a stub module. No
  credential file is read or written.

  Tests tagged `Q-IMPF-*` illustrate questions, not findings.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.ConnectionTest
  alias Hueworks.HomeAssistant.TokenProvider
  alias Hueworks.Import.Fetch
  alias Hueworks.Import.Normalize
  alias Hueworks.Schemas.Bridge
  alias Hueworks.Schemas.Bridge.Credentials

  # ---------------------------------------------------------------------------
  # BH-IMPF-7
  # ---------------------------------------------------------------------------

  defmodule SlowTokenEndpoint do
    @moduledoc false
    # Stands in for Home Assistant's /auth/token. In :hang mode it accepts the request and
    # does not answer until released, like a host that takes the connection and stalls.

    def post(_url, _body, _headers, _opts) do
      case Application.get_env(:hueworks, :impf2_token_endpoint_mode) do
        {:hang, test_pid} ->
          send(test_pid, {:token_request_started, self()})

          receive do
            :impf2_release -> {:error, %HTTPoison.Error{reason: :timeout}}
          end

        _fail_fast ->
          {:error, %HTTPoison.Error{reason: :timeout}}
      end
    end
  end

  describe "Home Assistant token provider" do
    setup do
      previous_client = Application.get_env(:hueworks, :home_assistant_auth_http_client)
      Application.put_env(:hueworks, :home_assistant_auth_http_client, SlowTokenEndpoint)

      server = Module.concat(__MODULE__, "TokenProvider#{System.unique_integer([:positive])}")
      start_supervised!({TokenProvider, name: server})

      on_exit(fn ->
        Application.delete_env(:hueworks, :impf2_token_endpoint_mode)
        restore_env(:home_assistant_auth_http_client, previous_client)
      end)

      {:ok, server: server}
    end

    @tag timeout: 60_000
    test "a token request that waits behind a slow refresh gets an error, not an exit", %{
      server: server
    } do
      now = System.system_time(:second)

      # Control: a current access token is answered without a refresh.
      assert {:ok, "access-current"} = token_for(oauth_bridge(now + 3_600), server)

      # Control: a refresh that fails inside the call timeout is an error tuple.
      Application.put_env(:hueworks, :impf2_token_endpoint_mode, :fail_fast)
      assert {:error, :temporarily_unavailable} = token_for(oauth_bridge(0), server)

      # The token endpoint now takes the request and stalls. The first caller (the event
      # stream, say) is inside the refresh.
      Application.put_env(:hueworks, :impf2_token_endpoint_mode, {:hang, self()})
      first = Task.async(fn -> token_for(oauth_bridge(0), server) end)
      assert_receive {:token_request_started, provider}, 2_000

      # A second caller (a light command, an import page) asks for the same bridge's token.
      second = token_for(oauth_bridge(0), server)

      Application.put_env(:hueworks, :impf2_token_endpoint_mode, :fail_fast)
      send(provider, :impf2_release)
      _ = Task.await(first, 20_000)

      assert {:error, _reason} = second
    end
  end

  # ---------------------------------------------------------------------------
  # BH-IMPF-8
  # ---------------------------------------------------------------------------

  describe "Zigbee2MQTT connection test" do
    setup do
      previous = Application.get_env(:hueworks, :z2m_snapshot_module)
      Application.put_env(:hueworks, :z2m_snapshot_module, Hueworks.Z2M.Snapshot)
      on_exit(fn -> restore_env(:z2m_snapshot_module, previous) end)
      :ok
    end

    @tag timeout: 60_000
    test "a broker that cannot be connected to is reported as a connection failure" do
      port = closed_loopback_port()

      # Control: nothing listens there.
      assert {:error, :econnrefused} =
               :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)

      assert {:error, message} = ConnectionTest.Z2M.test("127.0.0.1", %{"broker_port" => port})

      # The broker was never reached, so the message must not send the user to the topics.
      refute message =~ "waiting for MQTT snapshot topics"
      assert message =~ ~r/connect|reach|refus/i
    end
  end

  # ---------------------------------------------------------------------------
  # BH-IMPF-9
  # ---------------------------------------------------------------------------

  defmodule UnusableCertificateSsl do
    @moduledoc false
    # Returns what OTP's :ssl.connect/4 returned to ConnectionTest.Caseta in the hunter's
    # probe for a certificate file that is empty, is not PEM, or holds the private key:
    # {:options, {:certfile, path, :no_certs}}. The TCP connection had succeeded.

    def connect(_host, _port, opts, _timeout) do
      {:error, {:options, {:certfile, Keyword.fetch!(opts, :certfile), :no_certs}}}
    end

    def close(_socket), do: :ok
  end

  defmodule RefusedSsl do
    @moduledoc false
    def connect(_host, _port, _opts, _timeout), do: {:error, :econnrefused}
    def close(_socket), do: :ok
  end

  describe "Caseta connection test" do
    test "an unusable certificate file is reported as a credential problem" do
      staged = %{
        caseta_cert: "/srv/hueworks/credentials/caseta/synthetic-bridge.crt",
        caseta_key: "/srv/hueworks/credentials/caseta/synthetic-bridge.key",
        caseta_cacert: "/srv/hueworks/credentials/caseta/synthetic-bridge-ca.crt"
      }

      # Control: a refused connection is described as one.
      assert {:error, refused} = ConnectionTest.Caseta.test("10.0.0.9", staged, RefusedSsl)
      assert refused =~ "refused"

      assert {:error, message} =
               ConnectionTest.Caseta.test("10.0.0.9", staged, UnusableCertificateSsl)

      # The bridge answered; the uploaded file is the problem.
      refute message =~ "could not be reached"
      refute message =~ "Check the address and network"
      # No server file path and no Elixir term in the page.
      refute message =~ "/srv/hueworks/credentials"
      refute message =~ "{:options"
    end
  end

  # ---------------------------------------------------------------------------
  # BH-IMPF-10
  # ---------------------------------------------------------------------------

  describe "manual Home Assistant connection test" do
    test "a 200 reply that is not Home Assistant's configuration is a failed test" do
      home_assistant =
        start_http_listener([
          {"/api/config",
           {200, "application/json",
            Jason.encode!(%{"location_name" => "Synthetic Home", "version" => "2026.1.0"})}}
        ])

      # Control: the listener and the test agree on a real Home Assistant reply.
      assert {:ok, "Synthetic Home"} =
               ConnectionTest.HomeAssistant.test("127.0.0.1:#{home_assistant}", "synthetic-token")

      # Another web application on the LAN that answers every path with its own page.
      other_device =
        start_http_listener([
          {"", {200, "text/html", "<!doctype html><title>Some other device</title>"}}
        ])

      result = ConnectionTest.HomeAssistant.test("127.0.0.1:#{other_device}", "synthetic-token")

      assert {:error, _message} = result
    end
  end

  # ---------------------------------------------------------------------------
  # BH-IMPF-11
  # ---------------------------------------------------------------------------

  defmodule Latin1ErrorHttp do
    @moduledoc false
    # A device whose error page is ISO-8859-1: "Erreur interne: paramètre invalide".
    def get(_url, _headers, _opts) do
      {:ok,
       %HTTPoison.Response{
         status_code: 500,
         body: <<"Erreur interne: param", 0xE8, "tre invalide">>
       }}
    end
  end

  describe "connection test messages" do
    test "a failure message built from a reply body is valid UTF-8" do
      assert {:error, message} =
               ConnectionTest.Hue.test("10.0.0.9", "synthetic-key", http: Latin1ErrorHttp)

      # Control: this is the message that quotes the reply body.
      assert message =~ "HTTP 500"

      assert String.valid?(message)
    end
  end

  # ---------------------------------------------------------------------------
  # Questions
  # ---------------------------------------------------------------------------

  describe "BH-IMPF-12: a Hue light with no capabilities block is read from its type and state" do
    # Ian, 2026-11-29: infer it. A lamp that reports a color temperature supports one.
    test "a Hue colour light keeps colour and temperature when the bridge reports no capabilities" do
      with_capabilities =
        Map.put(hue_colour_light("With capabilities"), "capabilities", %{
          "control" => %{
            "colorgamuttype" => "B",
            "colorgamut" => [[0.675, 0.322], [0.409, 0.518], [0.167, 0.04]],
            "ct" => %{"min" => 153, "max" => 500}
          }
        })

      port =
        start_http_listener([
          {"/lights",
           {200, "application/json",
            Jason.encode!(%{
              "1" => with_capabilities,
              "2" => hue_colour_light("Without capabilities")
            })}},
          {"/groups", {200, "application/json", "{}"}}
        ])

      bridge = %Bridge{
        id: 1,
        type: :hue,
        name: "Hue",
        host: "127.0.0.1:#{port}",
        credentials: %Credentials{api_key: "synthetic-key"}
      }

      normalized = Normalize.Hue.normalize(bridge, Fetch.Hue.fetch_for_bridge(bridge))
      capabilities = Map.new(normalized.lights, &{&1.name, &1.capabilities})

      # Control: the same light with a capabilities block is a colour and temperature light.
      assert %{color: true, color_temp: true} = capabilities["With capabilities"]

      assert %{color: true, color_temp: true} = capabilities["Without capabilities"]
    end
  end

  describe "BH-IMPF-13: a Home Assistant light with no unique ID is skipped with a reason" do
    defmodule FakeHomeAssistant do
      @moduledoc false

      def connect(_host, _token), do: Agent.start_link(fn -> :connected end)

      def request(_connection, "config/entity_registry/list", _params) do
        {:ok,
         [
           %{
             "entity_id" => "light.office",
             "platform" => "demo",
             "device_id" => nil,
             "area_id" => nil,
             "config_entry_id" => "demo-entry",
             "unique_id" => "office-unique-id"
           }
         ]}
      end

      def request(_connection, "get_states", _params) do
        {:ok,
         [
           %{
             "entity_id" => "light.office",
             "state" => "on",
             "attributes" => %{"supported_color_modes" => ["brightness"]}
           },
           # Configured in YAML without a unique_id: it has a state and no registry entry.
           %{
             "entity_id" => "light.yaml_strip",
             "state" => "on",
             "attributes" => %{
               "friendly_name" => "YAML strip",
               "supported_color_modes" => ["brightness"]
             }
           }
         ]}
      end

      def request(_connection, "zha/groups", _params), do: {:error, :unsupported}
      def request(_connection, _registry, _params), do: {:ok, []}
    end

    # Ian, 2026-11-29: a light with no unique ID in Home Assistant is not imported, because
    # nothing would recognize it again after a rename. It is listed with the reason, so the
    # user knows to add a `unique_id` to its YAML.
    test "a Home Assistant light with a state and no registry entry is listed as skipped" do
      previous_client = Application.get_env(:hueworks, :ha_import_client)
      Application.put_env(:hueworks, :ha_import_client, FakeHomeAssistant)
      on_exit(fn -> restore_env(:ha_import_client, previous_client) end)

      bridge = %Bridge{
        id: 1,
        type: :ha,
        name: "Home Assistant",
        host: "127.0.0.1:8123",
        credentials: %Credentials{token: "synthetic-token"}
      }

      normalized =
        Normalize.HomeAssistant.normalize(bridge, Fetch.HomeAssistant.fetch_for_bridge(bridge))

      # Control: the registered light is imported, and the unregistered one is not.
      assert Enum.map(normalized.lights, & &1.source_id) == ["light.office"]

      assert [%{source_id: "light.yaml_strip", name: "YAML strip", reason: reason}] =
               Map.get(normalized, :skipped, [])

      assert reason =~ ~r/unique.id/i
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp token_for(bridge, server) do
    TokenProvider.token_for(bridge, server)
  catch
    :exit, reason -> {:exit, reason}
  end

  # A bridge that is not in the database, so the provider neither loads nor persists it.
  defp oauth_bridge(expires_at) do
    %Bridge{
      type: :ha,
      name: "Home Assistant",
      host: "127.0.0.1:8123",
      credentials: %Credentials{
        auth_type: "oauth",
        access_token: "access-current",
        refresh_token: "refresh-synthetic",
        client_id: "http://localhost:4002",
        expires_at: expires_at,
        auth_status: "ready"
      }
    }
  end

  defp hue_colour_light(name) do
    %{
      "name" => name,
      "type" => "Extended color light",
      "modelid" => "LCT001",
      "uniqueid" => "00:17:88:01:00:00:00:0#{:erlang.phash2(name, 9)}-0b",
      "state" => %{
        "on" => true,
        "bri" => 200,
        "hue" => 8_000,
        "sat" => 140,
        "xy" => [0.45, 0.41],
        "ct" => 366,
        "colormode" => "ct"
      }
    }
  end

  defp closed_loopback_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  # Routes are `{path_suffix, {status, content_type, body}}`; the first matching suffix wins.
  defp start_http_listener(routes) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        ip: {127, 0, 0, 1},
        reuseaddr: true,
        packet: :http_bin
      ])

    {:ok, port} = :inet.port(listener)
    spawn(fn -> accept_loop(listener, routes) end)
    on_exit(fn -> :gen_tcp.close(listener) end)
    port
  end

  defp accept_loop(listener, routes) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        serve(socket, routes)
        accept_loop(listener, routes)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(socket, routes) do
    with {:ok, {:http_request, _method, {:abs_path, path}, _version}} <-
           :gen_tcp.recv(socket, 0, 2_000) do
      drain_headers(socket)

      {status, content_type, body} =
        Enum.find_value(routes, {404, "application/json", "{}"}, fn {suffix, reply} ->
          if String.ends_with?(path, suffix), do: reply
        end)

      :gen_tcp.send(socket, [
        "HTTP/1.1 #{status} Reply\r\n",
        "content-type: #{content_type}\r\n",
        "content-length: #{byte_size(body)}\r\n",
        "connection: close\r\n\r\n",
        body
      ])
    end

    :gen_tcp.close(socket)
  end

  defp drain_headers(socket) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, :http_eoh} -> :ok
      {:ok, _header} -> drain_headers(socket)
      _other -> :ok
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:hueworks, key)
  defp restore_env(key, value), do: Application.put_env(:hueworks, key, value)
end
