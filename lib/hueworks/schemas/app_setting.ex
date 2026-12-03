defmodule Hueworks.Schemas.AppSetting do
  use Ecto.Schema
  import Ecto.Changeset

  alias Hueworks.AppSettings.HomeKitConfig
  alias Hueworks.Circadian.Config, as: CircadianConfig
  alias Hueworks.Control.TransitionPolicy

  @default_transition_ms 500
  @default_scale_transition_by_brightness true

  # Every NOT NULL column, so a blank form value is a field error, not a database error.
  @required_fields [
    :scope,
    :default_transition_ms,
    :scale_transition_by_brightness,
    :ha_export_enabled,
    :ha_export_scenes_enabled,
    :ha_export_area_selects_enabled,
    :ha_export_lights_enabled,
    :homekit_scenes_enabled,
    :api_enabled
  ]

  schema "app_settings" do
    field(:scope, :string, default: "global")
    field(:latitude, :float)
    field(:longitude, :float)
    field(:timezone, :string)
    field(:min_sunrise_time, :string)
    field(:max_sunrise_time, :string)
    field(:min_sunset_time, :string)
    field(:max_sunset_time, :string)
    field(:default_transition_ms, :integer, default: @default_transition_ms)

    field(:scale_transition_by_brightness, :boolean,
      default: @default_scale_transition_by_brightness
    )

    field(:ha_export_enabled, :boolean, default: false)
    field(:ha_export_scenes_enabled, :boolean, default: false)
    field(:ha_export_area_selects_enabled, :boolean, default: false)
    field(:ha_export_lights_enabled, :boolean, default: false)
    field(:ha_export_mqtt_host, :string)
    field(:ha_export_mqtt_port, :integer, default: 1883)
    field(:ha_export_mqtt_username, :string)
    field(:ha_export_mqtt_password, :string)
    field(:ha_export_discovery_prefix, :string, default: "homeassistant")
    field(:homekit_scenes_enabled, :boolean, default: false)
    field(:homekit_bridge_name, :string)
    field(:api_enabled, :boolean, default: false)
    field(:api_token, :string)
    field(:onboarding_path, :string)
    field(:onboarding_completed_at, :utc_datetime_usec)
    field(:onboarding_dismissed_at, :utc_datetime_usec)

    timestamps()
  end

  def changeset(app_setting, attrs) do
    app_setting
    |> cast(attrs, [
      :scope,
      :latitude,
      :longitude,
      :timezone,
      :min_sunrise_time,
      :max_sunrise_time,
      :min_sunset_time,
      :max_sunset_time,
      :default_transition_ms,
      :scale_transition_by_brightness,
      :ha_export_enabled,
      :ha_export_scenes_enabled,
      :ha_export_area_selects_enabled,
      :ha_export_lights_enabled,
      :ha_export_mqtt_host,
      :ha_export_mqtt_port,
      :ha_export_mqtt_username,
      :ha_export_mqtt_password,
      :ha_export_discovery_prefix,
      :homekit_scenes_enabled,
      :homekit_bridge_name,
      :api_enabled,
      :api_token,
      :onboarding_path,
      :onboarding_completed_at,
      :onboarding_dismissed_at
    ])
    |> validate_required(@required_fields)
    |> validate_inclusion(:scope, ["global"])
    |> validate_number(:latitude, greater_than_or_equal_to: -90, less_than_or_equal_to: 90)
    |> validate_number(:longitude, greater_than_or_equal_to: -180, less_than_or_equal_to: 180)
    |> validate_number(:default_transition_ms,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: TransitionPolicy.max_duration_ms()
    )
    |> validate_number(:ha_export_mqtt_port,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 65_535
    )
    |> validate_length(:ha_export_mqtt_host, max: 255)
    |> validate_length(:ha_export_mqtt_username, max: 255)
    |> validate_length(:ha_export_mqtt_password, max: 255)
    |> validate_length(:ha_export_discovery_prefix, min: 1, max: 255)
    |> validate_change(:homekit_bridge_name, fn :homekit_bridge_name, name ->
      case HomeKitConfig.bridge_name_problem(name) do
        :ok -> []
        {:error, message} -> [homekit_bridge_name: message]
      end
    end)
    |> validate_length(:api_token, min: 32, max: 255)
    |> validate_inclusion(:onboarding_path, ["ha_assisted", "direct"])
    |> CircadianConfig.validate_time_window(:min_sunrise_time, :max_sunrise_time)
    |> CircadianConfig.validate_time_window(:min_sunset_time, :max_sunset_time)
    |> validate_ha_export_requirements()
    |> validate_mqtt_host()
    |> validate_discovery_prefix()
    |> unique_constraint(:scope)
  end

  def global_changeset(app_setting, attrs) do
    app_setting
    |> changeset(attrs)
    |> validate_required([:latitude, :longitude, :timezone])
    |> validate_length(:timezone, min: 1, max: 128)
    |> validate_known_timezone()
  end

  # A zone the bundled database lacks (a browser's `Etc/Unknown`, or a zone newer than the
  # data) leaves `DateTime.now/1` and circadian calculation without an answer.
  # `Tzdata.zone_exists?/1` also accepts the legacy aliases browsers send (`US/Pacific`,
  # `Asia/Calcutta`).
  defp validate_known_timezone(changeset) do
    validate_change(changeset, :timezone, fn field, timezone ->
      if Tzdata.zone_exists?(timezone), do: [], else: [{field, "is not a known timezone"}]
    end)
  end

  # The exporter looks the host up as typed, so a pasted URL (`mqtt://host:1883`), a path,
  # whitespace, or `host:port` never connects. Not every colon is refused: an IPv6 literal
  # has several.
  defp validate_mqtt_host(changeset) do
    validate_change(changeset, :ha_export_mqtt_host, fn field, host ->
      if String.contains?(host, "/") or String.match?(host, ~r/\s/u) or
           String.match?(host, ~r/\A[^:]*:\d+\z/) do
        [{field, "must be the host name or address only; put the port in the port field"}]
      else
        []
      end
    end)
  end

  # Discovery topics are `<prefix>/<component>/...`, so the prefix must be a publishable
  # topic: no wildcards and no empty level (a leading, trailing, or doubled `/`).
  defp validate_discovery_prefix(changeset) do
    validate_change(changeset, :ha_export_discovery_prefix, fn field, prefix ->
      cond do
        String.contains?(prefix, ["+", "#"]) ->
          [{field, "must not contain + or #"}]

        "" in String.split(prefix, "/") ->
          [{field, "must not start or end with / or contain //"}]

        true ->
          []
      end
    end)
  end

  defp validate_ha_export_requirements(changeset) do
    if ha_export_enabled?(changeset) do
      changeset
      |> validate_required([:ha_export_mqtt_host])
      |> validate_required([:ha_export_discovery_prefix])
    else
      changeset
    end
  end

  defp ha_export_enabled?(changeset) do
    get_field(changeset, :ha_export_scenes_enabled) == true or
      get_field(changeset, :ha_export_area_selects_enabled) == true or
      get_field(changeset, :ha_export_lights_enabled) == true or
      get_field(changeset, :ha_export_enabled) == true
  end
end
