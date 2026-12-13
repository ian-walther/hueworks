defmodule Hueworks.Repo.Migrations.CreateExtendedWarmProfiles do
  use Ecto.Migration

  def up do
    validate_bands!()

    create table(:extended_warm_profiles) do
      add(:name, :string, null: false)
      add(:min_kelvin, :integer, null: false)

      add(:crossover_kelvin, :integer,
        null: false,
        check: %{
          name: "valid_warm_band",
          expr:
            "min_kelvin >= 1000 AND crossover_kelvin <= 6500 AND crossover_kelvin >= min_kelvin + 100"
        }
      )

      add(:warm_x, :float, null: false)
      add(:warm_y, :float, null: false)
      add(:crossover_x, :float, null: false)
      add(:crossover_y, :float, null: false)
      add(:bend, :float, null: false)

      timestamps()
    end

    create(unique_index(:extended_warm_profiles, [:name]))

    for table <- [:lights, :groups] do
      alter table(table) do
        add(:extended_warm_profile_id, references(:extended_warm_profiles, on_delete: :restrict))
      end

      create(index(table, [:extended_warm_profile_id]))
    end

    flush()

    execute(create_profiles_sql())

    for table <- ~w(lights groups) do
      execute("""
      UPDATE #{table}
      SET extended_warm_profile_id = (
        SELECT p.id FROM extended_warm_profiles p
        WHERE p.min_kelvin = #{minimum(table)}
          AND p.crossover_kelvin = #{crossover(table)}
      )
      WHERE #{has_band(table)}
      """)
    end

    for table <- [:lights, :groups] do
      alter table(table) do
        remove(:extended_kelvin_range)
        remove(:extended_min_kelvin)
      end
    end
  end

  # The old columns cannot represent a custom curve or independent crossover.
  def down do
    for table <- [:lights, :groups] do
      alter table(table) do
        add(:extended_kelvin_range, :boolean, default: false, null: false)
        add(:extended_min_kelvin, :integer)
      end
    end

    flush()

    for table <- [:lights, :groups] do
      execute("""
      UPDATE #{table}
      SET extended_kelvin_range = (extended_warm_profile_id IS NOT NULL),
          extended_min_kelvin = (
            SELECT p.min_kelvin FROM extended_warm_profiles p
            WHERE p.id = #{table}.extended_warm_profile_id
          )
      """)

      drop(index(table, [:extended_warm_profile_id]))

      alter table(table) do
        remove(:extended_warm_profile_id)
      end
    end

    drop(table(:extended_warm_profiles))
  end

  # Never drop a usable setting if it cannot be represented by an editable profile.
  defp validate_bands! do
    invalid =
      for table <- ~w(lights groups),
          [id, low, high] <-
            repo().query!("""
            SELECT id, #{minimum(table)}, #{crossover(table)} FROM #{table}
            WHERE #{has_band(table)}
              AND (#{minimum(table)} < 1000 OR #{crossover(table)} > 6500
                   OR #{crossover(table)} - #{minimum(table)} < 100)
            """).rows do
        "#{table} ##{id} (#{low}-#{high}K)"
      end

    if invalid != [] do
      raise "Unsupported extended-warm bands: #{Enum.join(invalid, ", ")}. " <>
              "Choose a band at least 100K wide within 1000-6500K or disable the extension before upgrading."
    end
  end

  # One profile per band. Use a model name only when all lights in the band
  # have that model and it identifies just one band. Groups have no model.
  defp create_profiles_sql do
    """
    WITH assignments AS (
      SELECT #{minimum("lights")} AS warmest, #{crossover("lights")} AS crossover,
             CASE WHEN json_valid(metadata) THEN
               coalesce(nullif(upper(trim(json_extract(metadata, '$.manufacturer'))), '') || ' ' ||
                        nullif(trim(json_extract(metadata, '$.model')), ''), '')
             ELSE '' END AS model
      FROM lights WHERE #{has_band("lights")}
      UNION ALL
      SELECT #{minimum("groups")}, #{crossover("groups")}, NULL
      FROM groups WHERE #{has_band("groups")}
    ), bands AS (
      SELECT warmest, crossover,
             CASE WHEN min(model) = max(model) THEN min(model) END AS model
      FROM assignments GROUP BY warmest, crossover
    )
    INSERT INTO extended_warm_profiles
      (name, min_kelvin, crossover_kelvin, warm_x, warm_y, crossover_x, crossover_y, bend,
       inserted_at, updated_at)
    SELECT CASE WHEN length(model) BETWEEN 1 AND 60 AND count(*) OVER (PARTITION BY model) = 1
                THEN model ELSE 'Warm ' || warmest || '-' || crossover || 'K' END,
           warmest, crossover, 0.50625, 0.42875, 0.459, 0.41, 0.016875,
           CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
    FROM bands
    """
  end

  defp minimum(table), do: "coalesce(#{table}.extended_min_kelvin, 2000)"

  defp crossover(table) do
    "coalesce(#{table}.actual_min_kelvin, max(2700, coalesce(#{table}.reported_min_kelvin, 0)))"
  end

  defp has_band(table) do
    "#{table}.extended_kelvin_range = TRUE AND #{table}.source IN ('ha', 'z2m') " <>
      "AND #{minimum(table)} < #{crossover(table)}"
  end
end
