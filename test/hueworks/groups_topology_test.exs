defmodule Hueworks.Groups.TopologyTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.Groups.Topology

  alias Hueworks.{Groups, Repo}
  alias Hueworks.Schemas.{Area, Group, GroupLight, Light}

  test "an Area move cascades to every strict subset and only the parent's lights" do
    bridge = insert_bridge!(%{name: "Hue", type: :hue, host: "test", credentials: %{}})
    area = Repo.insert!(%Area{name: "Downstairs"})

    [a, b, c, d] =
      for i <- 1..4 do
        Repo.insert!(%Light{
          bridge_id: bridge.id,
          source: :hue,
          source_id: to_string(i),
          name: "Light #{i}",
          enabled: i != 2
        })
      end

    group = fn name, members ->
      group =
        Repo.insert!(%Group{bridge_id: bridge.id, source: :hue, source_id: name, name: name})

      for light <- members, do: Repo.insert!(%GroupLight{group_id: group.id, light_id: light.id})
      group
    end

    parent = group.("Parent", [a, b, c])
    children = [group.("Pair", [a, b]), group.("Nested", [b]), group.("Overlap", [b, c])]
    others = [group.("Equal", [a, b, c]), group.("Empty", []), group.("Partial", [c, d])]

    assert {:ok, _} = Groups.update_settings(parent, %{area_id: area.id})
    for moved <- [a, b, c, parent | children], do: assert(Repo.reload!(moved).area_id == area.id)
    for untouched <- [d | others], do: assert(is_nil(Repo.reload!(untouched).area_id))
  end

  test "presentation_tree recursively decomposes scopes into maximal groups and leftover lights" do
    groups = [
      %{id: 1, name: "All", light_ids: [1, 2, 3, 4]},
      %{id: 2, name: "Upper", light_ids: [1, 2]},
      %{id: 3, name: "Left Side", light_ids: [1, 3]},
      %{id: 4, name: "Upper Accent", light_ids: [2]},
      %{id: 5, name: "Unavailable", light_ids: [1, 5]}
    ]

    topology = Topology.presentation_tree(groups, [1, 2, 3, 4, 99])

    assert Enum.map(topology.nodes, & &1.group_id) == [1]
    [all] = topology.nodes
    assert all.total_light_ids == [1, 2, 3, 4]
    assert all.light_ids == [4]
    assert Enum.map(all.children, & &1.group_id) == [3, 2]

    upper = Enum.find(all.children, &(&1.group_id == 2))
    assert upper.light_ids == [1]
    assert Enum.map(upper.children, & &1.group_id) == [4]

    upper_accent = Enum.find(upper.children, &(&1.group_id == 4))
    assert upper_accent.light_ids == [2]

    left_side = Enum.find(all.children, &(&1.group_id == 3))
    assert left_side.light_ids == [1, 3]
    assert left_side.children == []

    assert topology.ungrouped_light_ids == [99]
  end
end
