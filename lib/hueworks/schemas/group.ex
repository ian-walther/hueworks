defmodule Hueworks.Schemas.Group do
  use Ecto.Schema
  import Ecto.Changeset

  schema "groups" do
    field(:name, :string)
    field(:display_name, :string)
    field(:source, Ecto.Enum, values: [:hue, :caseta, :ha, :z2m])
    field(:source_id, :string)
    belongs_to(:bridge, Hueworks.Schemas.Bridge)
    belongs_to(:area, Hueworks.Schemas.Area)
    belongs_to(:parent_group, __MODULE__)
    belongs_to(:canonical_group, __MODULE__)
    field(:supports_color, :boolean, default: false)
    field(:supports_brightness, :boolean, default: true)
    field(:supports_temp, :boolean, default: false)
    field(:reported_min_kelvin, :integer)
    field(:reported_max_kelvin, :integer)
    field(:actual_min_kelvin, :integer)
    field(:actual_max_kelvin, :integer)
    field(:extended_min_kelvin, :integer)
    field(:extended_kelvin_range, :boolean, default: false)
    field(:enabled, :boolean, default: true)
    field(:ha_export_mode, Ecto.Enum, values: [:none, :switch, :light], default: :none)
    field(:homekit_export_mode, Ecto.Enum, values: [:none, :switch, :light], default: :none)
    field(:metadata, :map, default: %{})
    field(:external_id, :string)
    field(:normalized_json, :map, default: %{})
    has_many(:group_lights, Hueworks.Schemas.GroupLight)
    has_many(:lights, through: [:group_lights, :light])

    timestamps()
  end

  def changeset(group, attrs) do
    group
    |> cast(attrs, [
      :name,
      :display_name,
      :source,
      :source_id,
      :bridge_id,
      :area_id,
      :parent_group_id,
      :canonical_group_id,
      :supports_color,
      :supports_brightness,
      :supports_temp,
      :reported_min_kelvin,
      :reported_max_kelvin,
      :actual_min_kelvin,
      :actual_max_kelvin,
      :extended_min_kelvin,
      :extended_kelvin_range,
      :enabled,
      :ha_export_mode,
      :homekit_export_mode,
      :metadata,
      :external_id,
      :normalized_json
    ])
    |> put_default_display_name()
    |> validate_required([:name, :display_name, :source, :source_id, :bridge_id])
    |> validate_change(:parent_group_id, fn :parent_group_id, parent_group_id ->
      if group.id && parent_group_id == group.id do
        [parent_group_id: "cannot reference itself"]
      else
        []
      end
    end)
    |> validate_change(:canonical_group_id, fn :canonical_group_id, canonical_group_id ->
      if group.id && canonical_group_id == group.id do
        [canonical_group_id: "cannot reference itself"]
      else
        []
      end
    end)
    |> validate_actual_kelvin_source()
    |> Hueworks.Schemas.KelvinCalibration.validate()
    |> unique_constraint([:bridge_id, :source_id])
  end

  defp put_default_display_name(changeset) do
    case get_field(changeset, :display_name) do
      value when is_binary(value) and value != "" ->
        changeset

      _ ->
        case get_field(changeset, :name) do
          name when is_binary(name) and name != "" -> put_change(changeset, :display_name, name)
          _ -> changeset
        end
    end
  end

  defp validate_actual_kelvin_source(changeset) do
    source = get_field(changeset, :source)
    actual_min = get_field(changeset, :actual_min_kelvin)
    actual_max = get_field(changeset, :actual_max_kelvin)
    extended_min = get_field(changeset, :extended_min_kelvin)

    if source && source not in [:ha, :z2m] &&
         (not is_nil(actual_min) or not is_nil(actual_max) or not is_nil(extended_min)) do
      changeset
      |> add_error(:actual_min_kelvin, "only supported for HA and Z2M entities")
      |> add_error(:actual_max_kelvin, "only supported for HA and Z2M entities")
      |> add_error(:extended_min_kelvin, "only supported for HA and Z2M entities")
    else
      changeset
    end
  end
end
