defmodule Hueworks.Import.IdentifiersTest do
  use ExUnit.Case, async: true

  alias Hueworks.Import.Identifiers

  test "native and JSON keys select the same durable identifiers" do
    for {source, hardware} <- [
          hue: %{uniqueid: "hue-id"},
          ha: %{unique_id: "registry-id"},
          caseta: %{device_id: "device-id"},
          z2m: %{ieee_address: "ieee-id", id: 4}
        ] do
      light = %{source: source, source_id: "external", metadata: hardware}
      json = light |> Jason.encode!() |> Jason.decode!()
      assert Identifiers.light_external_id(light) == Identifiers.light_external_id(json)
      assert Identifiers.group_external_id(light) == Identifiers.group_external_id(json)
    end
  end

  test "light_external_id prefers stable identifiers by source" do
    hue_light = %{
      source: :hue,
      source_id: "1",
      metadata: %{"uniqueid" => "hue-unique"},
      identifiers: %{"mac" => "aa:bb:cc"}
    }

    assert Identifiers.light_external_id(hue_light) == "hue-unique"

    ha_light = %{
      source: :ha,
      source_id: "light.kitchen",
      metadata: %{"entity_id" => "light.kitchen"}
    }

    assert Identifiers.light_external_id(ha_light) == "light.kitchen"

    caseta_light = %{
      source: :caseta,
      source_id: "10",
      metadata: %{"device_id" => "caseta-123"},
      identifiers: %{"serial" => "serial-1"}
    }

    assert Identifiers.light_external_id(caseta_light) == "caseta-123"

    z2m_light = %{
      source: :z2m,
      source_id: "kitchen_strip",
      metadata: %{"ieee_address" => "0x00124b0029abc001"},
      identifiers: %{"ieee" => "0x00124b0029abc001"}
    }

    assert Identifiers.light_external_id(z2m_light) == "0x00124b0029abc001"
  end

  test "group_external_id falls back to source_id" do
    hue_group = %{
      source: "hue",
      source_id: "group-1",
      metadata: %{}
    }

    assert Identifiers.group_external_id(hue_group) == "group-1"

    z2m_group = %{
      source: :z2m,
      source_id: "kitchen_group",
      metadata: %{"id" => 15}
    }

    assert Identifiers.group_external_id(z2m_group) == "15"
  end
end
