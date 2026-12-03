defmodule Hueworks.Repo.Migrations.AddSupportsBrightness do
  use Ecto.Migration

  # Lights and groups default to "can dim" so nothing changes on upgrade, then take the
  # brightness capability their last import recorded, where one was recorded. Lutron rows
  # are the exception: their recorded capability came from an older rule that called only
  # "...Dimmer" types dimmable, so they take the encoder's rule from their stored type
  # instead (a zone dims unless its type names a switch).
  def up do
    for table <- [:lights, :groups] do
      alter table(table) do
        add(:supports_brightness, :boolean, null: false, default: true)
      end

      execute("""
      UPDATE #{table}
      SET supports_brightness = 0
      WHERE source IS NOT 'caseta'
        AND json_valid(normalized_json)
        AND json_type(normalized_json, '$.capabilities.brightness') = 'false'
      """)

      execute("""
      UPDATE #{table}
      SET supports_brightness = 0
      WHERE source = 'caseta'
        AND json_valid(metadata)
        AND json_type(metadata, '$.type') = 'text'
        AND instr(lower(json_extract(metadata, '$.type')), 'switch') > 0
      """)
    end
  end

  def down do
    for table <- [:lights, :groups] do
      alter table(table) do
        remove(:supports_brightness)
      end
    end
  end
end
