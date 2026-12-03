defmodule HueworksWeb.ApiBugHuntTest do
  @moduledoc """
  Failing reproductions for open findings in planning/bug-hunt/01-findings.md.
  Excluded from the default run; use `mix test --only bug_hunt`.

  The MCP adapter cases (BH-API-4, BH-API-5) live in `mcp/test/bug_hunt.test.ts`.
  """

  use HueworksWeb.ConnCase, async: false

  alias Hueworks.AppSettings
  alias Hueworks.Control.{DesiredState, State, TraceBuffer}
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}

  setup do
    TraceBuffer.clear()
    assert {:ok, _settings} = AppSettings.enable_api_access()
    %{token: AppSettings.api_token()}
  end

  describe "BH-SCN-5: a level sent to a light that is off switches it on (API)" do
    test "brightness and temperature sent to an off target switch it on at that level", %{
      token: token
    } do
      %{light: light, group: group} = fixture()

      # Control: on a light that is on, the same request is accepted and lands in desired state.
      _ = State.put(:light, light.id, %{power: :on, brightness: 100, kelvin: 3000})
      _ = DesiredState.put(:light, light.id, %{power: :on, brightness: 100, kelvin: 3000})

      assert %{"accepted_intent" => %{"brightness" => 60}, "plan" => %{"action_count" => 1}} =
               token |> control("lights", light.id, %{"brightness" => 60}) |> json_response(200)

      assert %{brightness: 60} = DesiredState.get(:light, light.id)

      # The light is turned off through the API, as a user would.
      assert %{"accepted_intent" => %{"power" => "off"}} =
               token |> control("lights", light.id, %{"power" => "off"}) |> json_response(200)

      _ = State.put(:light, light.id, %{power: :off})
      assert DesiredState.get(:light, light.id) == %{power: :off}

      # Each case starts from a light HueWorks switched off.
      for {path, id, command, expected} <- [
            {"lights", light.id, %{"brightness" => 40}, %{power: :on, brightness: 40}},
            {"lights", light.id, %{"kelvin" => 2700}, %{power: :on, kelvin: 2700}},
            {"groups", group.id, %{"brightness" => 55}, %{power: :on, brightness: 55}}
          ] do
        _ = DesiredState.put(:light, light.id, %{power: :off})
        _ = State.put(:light, light.id, %{power: :off})

        assert %{"accepted_intent" => _} =
                 token |> control(path, id, command) |> json_response(200)

        desired = DesiredState.get(:light, light.id)

        assert Map.take(desired, Map.keys(expected)) == expected,
               "#{inspect({path, command})} left desired state at #{inspect(desired)}"
      end
    end
  end

  describe "BH-API-2: a malformed request is answered with its own 4xx status" do
    test "a JSON body that does not parse is answered with 400", %{token: token} do
      %{light: light} = fixture()

      # Control: an error status the error view knows how to render is sent as that status.
      assert "Page not found" =
               build_conn()
               |> api_auth(token)
               |> get("/api/v1/no-such-endpoint")
               |> response(404)

      assert {400, _headers, _body} =
               assert_error_sent(400, fn ->
                 build_conn()
                 |> api_auth(token)
                 |> put_req_header("content-type", "application/json")
                 |> post("/api/v1/lights/#{light.id}/control", "{\"power\": ")
               end)
    end
  end

  describe "BH-API-3: an ID too large for the database is answered as not found or invalid" do
    test "an ID one past the 64-bit range gets a 4xx response", %{token: token} do
      # Control: the largest 64-bit ID is an ordinary miss.
      assert %{"error" => %{"code" => "not_found"}} =
               build_conn()
               |> api_auth(token)
               |> get("/api/v1/lights/9223372036854775807")
               |> json_response(404)

      conn = build_conn() |> api_auth(token) |> get("/api/v1/lights/9223372036854775808")

      assert conn.status in [400, 404]
    end
  end

  describe "BH-API-6: the bearer scheme is matched without regard to case" do
    test "a lowercase bearer scheme with the right token is accepted", %{token: token} do
      assert %{"api_version" => "v1"} =
               build_conn() |> api_auth(token) |> get("/api/v1/status") |> json_response(200)

      assert %{"api_version" => "v1"} =
               build_conn()
               |> put_req_header("authorization", "bearer #{token}")
               |> get("/api/v1/status")
               |> json_response(200)
    end

    test "a header without a usable bearer credential is still refused", %{token: token} do
      assert %{"error" => %{"code" => "unauthorized"}} =
               build_conn() |> get("/api/v1/status") |> json_response(401)

      for header <- [token, "Basic #{token}", "Bearer  #{token}", "Bearer ", "bearer"] do
        assert %{"error" => %{"code" => "unauthorized"}} =
                 build_conn()
                 |> put_req_header("authorization", header)
                 |> get("/api/v1/status")
                 |> json_response(401),
               "#{inspect(header)} was accepted"
      end
    end
  end

  describe "BH-API-7: light counts cover only the lights a user can use" do
    # Ian, 2026-11-29. Search keeps listing every row on purpose; a count is a summary and
    # should match the Lights page.
    test "a hidden duplicate and a disabled light are not counted" do
      %{light: lamp} = fixture()
      area_id = lamp.area_id

      row = fn name, attrs ->
        Repo.insert!(
          struct!(
            %Light{
              name: name,
              display_name: name,
              source: :hue,
              source_id: name,
              bridge_id: lamp.bridge_id,
              area_id: area_id
            },
            attrs
          )
        )
      end

      # The same bulb reached through a second bridge and linked to the lamp, and a light
      # the user disabled.
      row.("hunt-duplicate", canonical_light_id: lamp.id)
      row.("hunt-disabled", enabled: false)

      # Control: the Area's detail still lists all three rows, each saying what it is.
      assert {:ok, %{lights: listed}} = Hueworks.Api.area(area_id)
      assert length(listed) == 3

      index = Enum.find(Hueworks.Api.areas(), &(&1.id == area_id))

      assert {index.entity_counts.lights, Hueworks.Api.status().counts.lights} == {1, 1}
    end
  end

  defp control(token, path, id, command) do
    build_conn() |> api_auth(token) |> post("/api/v1/#{path}/#{id}/control", command)
  end

  defp api_auth(conn, token), do: put_req_header(conn, "authorization", "Bearer #{token}")

  defp fixture do
    area = Repo.insert!(%Area{name: "Hunt Area"})

    bridge =
      insert_bridge!(%{
        name: "Hunt Bridge",
        type: :hue,
        host: "192.0.2.10",
        credentials: %{"api_key" => "test"}
      })

    light =
      Repo.insert!(%Light{
        name: "Hunt Light",
        display_name: "Hunt Light",
        source: :hue,
        source_id: "hunt-light",
        bridge_id: bridge.id,
        area_id: area.id,
        supports_temp: true,
        supports_color: true
      })

    group =
      Repo.insert!(%Group{
        name: "Hunt Group",
        display_name: "Hunt Group",
        source: :hue,
        source_id: "hunt-group",
        bridge_id: bridge.id,
        area_id: area.id
      })

    Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
    %{area: area, light: light, group: group, bridge: bridge}
  end
end
