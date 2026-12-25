defmodule Hueworks.Schemas.MetaSceneSelection do
  use Ecto.Schema

  @primary_key false
  schema "meta_scene_selections" do
    belongs_to(:meta_scene, Hueworks.Schemas.MetaScene, primary_key: true)
    belongs_to(:area, Hueworks.Schemas.Area, primary_key: true)
    belongs_to(:scene, Hueworks.Schemas.Scene)
  end
end
