defmodule Hueworks.ControlTargets do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Groups
  alias Hueworks.Repo
  alias Hueworks.Schemas.{Group, Light}

  def fetch_entity(:light, light_id) when is_integer(light_id) do
    Repo.one(
      from(l in Light,
        where: l.id == ^light_id and is_nil(l.canonical_light_id)
      )
    )
    |> Repo.preload([:area, :extended_warm_profile])
  end

  def fetch_entity(:group, group_id) when is_integer(group_id) do
    Repo.one(
      from(g in Group,
        where: g.id == ^group_id and is_nil(g.canonical_group_id)
      )
    )
    |> Repo.preload([:area, :extended_warm_profile])
    |> case do
      nil -> nil
      group -> %{group | lights: Groups.control_lights(group.id)}
    end
  end

  def fetch_entity(_kind, _id), do: nil

  # fetch_entity/2 already loaded the members. The group's own Area does
  # not determine whether a command can reach any of them.
  def has_placed_light?(%Light{area_id: id}), do: is_integer(id)
  def has_placed_light?(%Group{lights: lights}), do: Enum.any?(lights, &has_placed_light?/1)

  def control_target(%Light{id: id}), do: [id]
  def control_target(%Group{lights: lights}) when is_list(lights), do: Enum.map(lights, & &1.id)
  def control_target(%Group{id: id}), do: Groups.member_light_ids(id)
end
