defmodule Hueworks.ImportFetchBugHuntTest do
  @moduledoc """
  Candidates for the IMP-F chunk of planning/bug-hunt/00-plan.md (import fetch, bridge
  onboarding, connection tests). Every test here is expected to fail until its finding is
  fixed.

      mix test test/hueworks/import_fetch_bug_hunt_test.exs --include bug_hunt

  The Hue cases talk to a throwaway HTTP listener on 127.0.0.1 with an ephemeral port,
  because `Hueworks.Import.Fetch.Hue` has no injectable HTTP client. Nothing leaves the
  loopback interface.
  """

  use ExUnit.Case, async: false

  alias Hueworks.ConnectionTest
  alias Hueworks.HomeAssistant.Host
  alias Hueworks.Import.Pipeline
  alias Hueworks.Schemas.Bridge

  # -- Hue import fetch ------------------------------------------------------------------

  # The Hue v1 API answers every request for an unknown or deleted API key with HTTP 200
  # and a JSON array: [{"error": {"type": 1, "description": "unauthorized user"}}].
  test "a Hue reply that carries an API error is an import failure, not an empty bridge" do
    healthy =
      start_fake_hue_bridge([
        {"/lights", {200, Jason.encode!(%{"1" => hue_light("Desk lamp")})}},
        {"/groups", {200, "{}"}}
      ])

    assert {:ok, %{lights: %{"1" => %{name: "Desk lamp"}}}} = Pipeline.fetch_raw(healthy)

    unauthorized =
      Jason.encode!([
        %{"error" => %{"type" => 1, "address" => "/lights", "description" => "unauthorized user"}}
      ])

    revoked =
      start_fake_hue_bridge([
        {"/lights", {200, unauthorized}},
        {"/groups", {200, unauthorized}}
      ])

    assert {:error, message} = Pipeline.fetch_raw(revoked)
    assert is_binary(message)
  end

  test "an unreachable Hue bridge is reported in plain language" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    assert {:error, message} = Pipeline.fetch_raw(hue_bridge(port))
    refute message =~ "function clause"
    refute message =~ "Access.get"
  end

  # -- Hue connection test ---------------------------------------------------------------

  # `GET /api/<key>/config` is the one Hue v1 resource an unknown key may read: the bridge
  # returns the short public config (name, bridgeid, versions) instead of an error.
  test "the Hue connection test rejects an API key the bridge does not know" do
    assert {:ok, %{name: "Philips hue"}} =
             ConnectionTest.Hue.test("192.168.1.10", "paired-key", http: __MODULE__.FakeHueHttp)

    assert {:error, message} =
             ConnectionTest.Hue.test("192.168.1.10", "mistyped-key", http: __MODULE__.FakeHueHttp)

    assert is_binary(message)
  end

  test "the Hue connection test rejects a 200 reply that is a Hue error array" do
    assert {:error, message} =
             ConnectionTest.Hue.test("192.168.1.10", "mistyped-key",
               http: __MODULE__.ErrorArrayHueHttp
             )

    assert is_binary(message)
  end

  # -- Home Assistant import fetch -------------------------------------------------------

  # The websocket client returns {:error, map} for a `success: false` result and
  # {:error, :timeout} after ten seconds. ConnectionValidator treats the same failure as
  # :inventory_unavailable.
  test "a Home Assistant entity-registry read that fails is an import failure, not an empty instance" do
    use_fake_home_assistant(%{})

    bridge = %Bridge{
      id: 1,
      type: :ha,
      name: "Home Assistant",
      host: "ha.invalid:8123",
      credentials: %Bridge.Credentials{token: "token"}
    }

    assert {:ok, %{light_entities: [%{entity_id: "light.office"}]}} = Pipeline.fetch_raw(bridge)

    use_fake_home_assistant(%{
      "config/entity_registry/list" =>
        {:error, %{"code" => "unknown_error", "message" => "Unknown error"}}
    })

    assert {:error, message} = Pipeline.fetch_raw(bridge)
    assert is_binary(message)
  end

  # -- Home Assistant address handling ---------------------------------------------------

  test "the Home Assistant connection test answers an address that has a path with an error message" do
    pasted = "http://ha.invalid:8123/lovelace/0"

    assert Host.validate(pasted) == {:error, :invalid_host}

    result =
      try do
        ConnectionTest.HomeAssistant.test(pasted, "token")
      rescue
        error -> {:raised, error}
      end

    assert {:error, message} = result
    assert is_binary(message)
  end

  test "a Home Assistant address keeps its explicit port when it ends with a slash" do
    assert Host.base_url("ha.local:8124") == "http://ha.local:8124"
    assert Host.base_url("http://ha.local:8124/") == "http://ha.local:8124"

    assert Host.base_url("ha.local:8124/") == "http://ha.local:8124"
  end

  # -- Fixtures --------------------------------------------------------------------------

  defmodule FakeHueHttp do
    @moduledoc false

    def get(url, _headers, _opts) do
      ["api", key | resource] =
        url |> URI.parse() |> Map.fetch!(:path) |> String.split("/", trim: true)

      {:ok, %HTTPoison.Response{status_code: 200, body: Jason.encode!(reply(key, resource))}}
    end

    defp reply("paired-key", ["config"]) do
      Map.merge(public_config(), %{
        "ipaddress" => "192.168.1.10",
        "linkbutton" => false,
        "whitelist" => %{"paired-key" => %{"name" => "hueworks#test"}}
      })
    end

    defp reply("paired-key", _resource), do: %{}
    defp reply(_unknown_key, ["config"]), do: public_config()

    defp reply(_unknown_key, resource) do
      [
        %{
          "error" => %{
            "type" => 1,
            "address" => "/" <> Enum.join(resource, "/"),
            "description" => "unauthorized user"
          }
        }
      ]
    end

    defp public_config do
      %{
        "name" => "Philips hue",
        "bridgeid" => "001788FFFE111111",
        "mac" => "00:17:88:11:11:11",
        "modelid" => "BSB002",
        "apiversion" => "1.65.0",
        "swversion" => "1965111030",
        "datastoreversion" => "163",
        "factorynew" => false,
        "replacesbridgeid" => nil,
        "starterkitid" => ""
      }
    end
  end

  defmodule ErrorArrayHueHttp do
    @moduledoc false

    def get(_url, _headers, _opts) do
      body =
        Jason.encode!([
          %{"error" => %{"type" => 1, "address" => "/", "description" => "unauthorized user"}}
        ])

      {:ok, %HTTPoison.Response{status_code: 200, body: body}}
    end
  end

  defmodule FakeHomeAssistant do
    @moduledoc false

    def connect(_host, _token), do: Agent.start_link(fn -> :connected end)

    def request(_connection, type, _params) do
      :hueworks
      |> Application.get_env(:impf_bug_hunt_ha_responses, %{})
      |> Map.get_lazy(type, fn -> healthy(type) end)
    end

    defp healthy("config/entity_registry/list") do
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

    defp healthy("get_states") do
      {:ok,
       [
         %{
           "entity_id" => "light.office",
           "state" => "on",
           "attributes" => %{"supported_color_modes" => ["brightness"]}
         }
       ]}
    end

    defp healthy("zha/groups"), do: {:error, :unsupported}
    defp healthy(_registry), do: {:ok, []}
  end

  defp use_fake_home_assistant(responses) do
    previous_client = Application.get_env(:hueworks, :ha_import_client)

    Application.put_env(:hueworks, :ha_import_client, __MODULE__.FakeHomeAssistant)
    Application.put_env(:hueworks, :impf_bug_hunt_ha_responses, responses)

    on_exit(fn ->
      Application.delete_env(:hueworks, :impf_bug_hunt_ha_responses)

      if previous_client do
        Application.put_env(:hueworks, :ha_import_client, previous_client)
      else
        Application.delete_env(:hueworks, :ha_import_client)
      end
    end)
  end

  defp hue_light(name) do
    %{
      "name" => name,
      "type" => "Dimmable light",
      "modelid" => "LWB010",
      "uniqueid" => "00:17:88:01:00:00:00:01-0b",
      "state" => %{"on" => true, "bri" => 200},
      "capabilities" => %{"control" => %{"mindimlevel" => 5000}}
    }
  end

  defp hue_bridge(port) do
    %Bridge{
      id: 1,
      type: :hue,
      name: "Hue",
      host: "127.0.0.1:#{port}",
      credentials: %Bridge.Credentials{api_key: "bug-hunt-key"}
    }
  end

  defp start_fake_hue_bridge(routes) do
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

    hue_bridge(port)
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

      {status, body} =
        Enum.find_value(routes, {404, "{}"}, fn {suffix, reply} ->
          if String.ends_with?(path, suffix), do: reply
        end)

      :gen_tcp.send(socket, [
        "HTTP/1.1 #{status} Reply\r\n",
        "content-type: application/json\r\n",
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
end
