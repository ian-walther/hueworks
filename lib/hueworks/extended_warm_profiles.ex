defmodule Hueworks.ExtendedWarmProfiles do
  @moduledoc """
  Named extended-warm profiles and their light and group assignments.

  Editing a profile intentionally changes every assigned light and group.
  Duplicate a profile to tune one fixture separately. Profiles in use cannot be
  deleted; reassign their lights and groups first.
  """

  import Ecto.Query, only: [from: 2]

  alias Hueworks.Control.Recalibration
  alias Hueworks.EntitySettings
  alias Hueworks.Kelvin.ExtendedWarm
  alias Hueworks.Repo
  alias Hueworks.Schemas.{ExtendedWarmProfile, Group, GroupLight, Light}

  def list_profiles do
    Repo.all(from(p in ExtendedWarmProfile, order_by: [asc: p.name, asc: p.id]))
  end

  def count_profiles, do: Repo.aggregate(ExtendedWarmProfile, :count)

  def list_profiles_with_assignments do
    profiles = list_profiles()
    lights = names_by_profile(Light)
    groups = names_by_profile(Group)

    for profile <- profiles do
      %{
        profile: profile,
        lights: Map.get(lights, profile.id, []),
        groups: Map.get(groups, profile.id, [])
      }
    end
  end

  defp names_by_profile(schema) do
    from(e in schema,
      where: not is_nil(e.extended_warm_profile_id),
      select: map(e, [:id, :name, :display_name, :extended_warm_profile_id])
    )
    |> Repo.all()
    |> Enum.sort_by(&String.downcase(&1.display_name || &1.name))
    |> Enum.group_by(& &1.extended_warm_profile_id)
  end

  def get_profile(id) when is_integer(id), do: Repo.get(ExtendedWarmProfile, id)
  def get_profile(_id), do: nil

  @doc "Lights and groups using the profile, sorted by display name."
  def assignments(profile_id) when is_integer(profile_id) do
    %{
      lights: assigned(Light, profile_id),
      groups: assigned(Group, profile_id)
    }
  end

  def new_profile_attrs, do: Map.put(ExtendedWarm.defaults(), :name, "")

  def change_profile(%ExtendedWarmProfile{} = profile, attrs \\ %{}) do
    ExtendedWarmProfile.changeset(profile, attrs)
  end

  def create_profile(attrs) do
    %ExtendedWarmProfile{}
    |> ExtendedWarmProfile.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Save only the curve and (when supplied) assignment scope the editor reviewed.
  An immediate transaction keeps other writers out between both checks and the
  update. No hardware work is published until that transaction has committed.
  """
  def update_profile(profile, attrs, reviewed \\ nil) do
    with {:ok, {updated, entities}} <-
           EntitySettings.transaction(fn -> save(profile, attrs, reviewed) end) do
      if ExtendedWarmProfile.encoding(updated) != ExtendedWarmProfile.encoding(profile) do
        entities
        |> Enum.map(
          &{%{&1 | extended_warm_profile: profile}, %{&1 | extended_warm_profile: updated}}
        )
        |> Recalibration.apply_changes()
      end

      {:ok, updated}
    end
  end

  defp save(profile, attrs, reviewed) do
    current = get_profile(profile.id)
    fields = ExtendedWarmProfile.fields()

    if is_nil(current) or Map.take(current, fields) != Map.take(profile, fields),
      do: Repo.rollback(:stale)

    assigned = assignments(profile.id)
    if reviewed && scope(assigned) != scope(reviewed), do: Repo.rollback(:stale)

    case current |> change_profile(attrs) |> Repo.update() do
      {:ok, updated} -> {updated, assigned.lights ++ assigned.groups}
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp scope(%{lights: lights, groups: groups}) do
    MapSet.new(lights ++ groups, fn entity ->
      {entity.__struct__, entity.id, entity.display_name || entity.name,
       Hueworks.Kelvin.profile_supported?(entity), Hueworks.Kelvin.native_range(entity)}
    end)
  end

  def duplicate_profile(id) when is_integer(id) do
    case get_profile(id) do
      nil ->
        {:error, :not_found}

      profile ->
        profile
        |> Map.take(ExtendedWarmProfile.fields())
        |> Map.put(:name, copy_name(profile.name))
        |> create_profile()
    end
  end

  def delete_profile(id) when is_integer(id) do
    Repo.transaction(
      fn ->
        profile = get_profile(id) || Repo.rollback(:not_found)

        if assigned?(Light, id) or assigned?(Group, id), do: Repo.rollback(:in_use)

        Repo.delete!(profile)
      end,
      mode: :immediate
    )
  end

  @doc """
  A group's member lights with their profiles. Used to explain group compatibility.
  """
  def group_members(group_id) when is_integer(group_id) do
    Repo.all(
      from(l in Light,
        join: gl in GroupLight,
        on: gl.light_id == l.id,
        where: gl.group_id == ^group_id,
        order_by: [asc: l.name]
      )
    )
    |> Repo.preload(:extended_warm_profile)
  end

  defp assigned?(schema, id) do
    Repo.exists?(from(e in schema, where: e.extended_warm_profile_id == ^id))
  end

  defp assigned(schema, profile_id) do
    fields = ~w(id name display_name bridge_id area_id source supports_color supports_temp
      ha_export_mode actual_min_kelvin actual_max_kelvin reported_min_kelvin reported_max_kelvin
      extended_warm_profile_id)a
    fields = if schema == Light, do: [:canonical_light_id | fields], else: fields

    from(e in schema,
      where: e.extended_warm_profile_id == ^profile_id,
      select: struct(e, ^fields),
      select_merge: %{metadata: type(fragment("json_remove(?, '$.raw')", e.metadata), :map)}
    )
    |> Repo.all()
    |> Enum.sort_by(&String.downcase(&1.display_name || &1.name))
  end

  defp copy_name(name) do
    prefix = String.slice(name, 0, 32) <> "% Copy%"

    existing =
      from(p in ExtendedWarmProfile, where: like(p.name, ^prefix), select: p.name)
      |> Repo.all()
      |> MapSet.new()

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(fn
      1 -> " Copy"
      n -> " Copy #{n}"
    end)
    |> Stream.map(&(String.slice(name, 0, 60 - String.length(&1)) <> &1))
    |> Enum.find(&(not MapSet.member?(existing, &1)))
  end
end
