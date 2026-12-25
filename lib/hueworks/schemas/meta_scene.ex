defmodule Hueworks.Schemas.MetaScene do
  use Ecto.Schema
  import Ecto.Changeset

  alias Hueworks.Schemas.{MetaSceneSelection, Name}

  def ready_option, do: "Ready"

  schema "meta_scenes" do
    field(:name, :string)
    has_many(:selections, MetaSceneSelection)
    timestamps()
  end

  def changeset(meta_scene, name) do
    meta_scene
    |> cast(%{name: name}, [:name])
    |> validate_required([:name])
    |> Name.validate()
    |> validate_exclusion(:name, [ready_option()],
      message: "is reserved for the Home Assistant selector"
    )
    |> unique_constraint(:name)
  end
end
