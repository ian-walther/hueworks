defmodule Hueworks.HomeKit.Config do
  @moduledoc false

  alias Hueworks.AppSettings.HomeKitConfig
  alias Hueworks.HomeKit.Identity
  alias Hueworks.Instance
  alias Hueworks.Schemas.AppSetting

  @model "HueWorks HomeKit Bridge"
  @accessory_type_bridge 2

  defstruct [
    :bridge_name,
    :data_path,
    :identifier,
    :pairing_code,
    :setup_id,
    :scenes_enabled
  ]

  def from_settings(%AppSetting{} = settings) do
    bridge_name = HomeKitConfig.advertised_bridge_name(settings.homekit_bridge_name)
    data_path = data_path()
    identity = Identity.load(data_path)

    %__MODULE__{
      bridge_name: bridge_name,
      data_path: data_path,
      identifier: identity.identifier,
      pairing_code: identity.pairing_code,
      setup_id: identity.setup_id,
      scenes_enabled: settings.homekit_scenes_enabled == true
    }
  end

  def model, do: @model
  def accessory_type_bridge, do: @accessory_type_bridge

  defp data_path do
    Application.get_env(:hueworks, :homekit_data_path) ||
      Path.join(["data", "homekit", Instance.slug()])
  end
end
