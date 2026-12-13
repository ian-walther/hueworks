defmodule Hueworks.Schemas.Light do
  use Ecto.Schema
  import Ecto.Changeset

  schema "lights" do
    field(:name, :string)
    field(:display_name, :string)
    field(:source, Ecto.Enum, values: [:hue, :caseta, :ha, :z2m])
    field(:source_id, :string)
    belongs_to(:bridge, Hueworks.Schemas.Bridge)
    belongs_to(:area, Hueworks.Schemas.Area)
    belongs_to(:canonical_light, __MODULE__)
    belongs_to(:extended_warm_profile, Hueworks.Schemas.ExtendedWarmProfile)
    has_many(:scene_component_lights, Hueworks.Schemas.SceneComponentLight)
    has_many(:scene_components, through: [:scene_component_lights, :scene_component])
    field(:reported_min_kelvin, :integer)
    field(:reported_max_kelvin, :integer)
    field(:actual_min_kelvin, :integer)
    field(:actual_max_kelvin, :integer)
    field(:supports_color, :boolean, default: false)
    field(:supports_brightness, :boolean, default: true)
    field(:supports_temp, :boolean, default: false)
    field(:enabled, :boolean, default: true)
    field(:ha_export_mode, Ecto.Enum, values: [:none, :switch, :light], default: :none)
    field(:homekit_export_mode, Ecto.Enum, values: [:none, :switch, :light], default: :none)
    field(:metadata, :map, default: %{})
    field(:external_id, :string)
    field(:normalized_json, :map, default: %{})

    timestamps()
  end

  def changeset(light, attrs) do
    light
    |> cast(attrs, [
      :name,
      :display_name,
      :source,
      :source_id,
      :bridge_id,
      :area_id,
      :canonical_light_id,
      :reported_min_kelvin,
      :reported_max_kelvin,
      :actual_min_kelvin,
      :actual_max_kelvin,
      :extended_warm_profile_id,
      :supports_color,
      :supports_brightness,
      :supports_temp,
      :enabled,
      :ha_export_mode,
      :homekit_export_mode,
      :metadata,
      :external_id,
      :normalized_json
    ])
    |> put_default_display_name()
    |> validate_required([:name, :display_name, :source, :source_id, :bridge_id])
    |> validate_change(:canonical_light_id, fn :canonical_light_id, canonical_light_id ->
      if light.id && canonical_light_id == light.id do
        [canonical_light_id: "cannot reference itself"]
      else
        []
      end
    end)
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
end
