defmodule Hueworks.Repo.Migrations.CreateMetaScenes do
  use Ecto.Migration

  def change do
    create table(:meta_scenes) do
      add(:name, :string, null: false)
      timestamps()
    end

    create(unique_index(:meta_scenes, [:name]))

    create table(:meta_scene_selections, primary_key: false) do
      add(:meta_scene_id, references(:meta_scenes, on_delete: :delete_all),
        primary_key: true,
        null: false
      )

      add(:area_id, references(:areas, on_delete: :delete_all), primary_key: true, null: false)
      add(:scene_id, references(:scenes, on_delete: :delete_all), null: false)
    end

    create(index(:meta_scene_selections, [:scene_id]))
  end
end
