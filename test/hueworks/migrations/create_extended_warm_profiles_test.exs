defmodule Hueworks.Migrations.CreateExtendedWarmProfilesTest do
  use ExUnit.Case, async: false

  alias Hueworks.Kelvin.ExtendedWarm
  alias Hueworks.Repo.Migrations.CreateExtendedWarmProfiles
  alias Hueworks.Schemas.ExtendedWarmProfile

  defmodule UpgradeRepo do
    use Ecto.Repo, otp_app: :hueworks, adapter: Ecto.Adapters.SQLite3
  end

  @version 20_261_212_120_000
  @controller %{"manufacturer" => "Gledopto", "model" => "GL-C-008P"}

  setup do
    path = Path.join(System.tmp_dir!(), "hueworks_warm_#{System.unique_integer([:positive])}.db")
    start_supervised!({UpgradeRepo, database: path, pool_size: 1, log: false})
    on_exit(fn -> Enum.each(["", "-shm", "-wal"], &File.rm(path <> &1)) end)

    unless Code.ensure_loaded?(CreateExtendedWarmProfiles) do
      Code.require_file(
        Application.app_dir(
          :hueworks,
          "priv/repo/migrations/#{@version}_create_extended_warm_profiles.exs"
        )
      )
    end

    for table <- ~w(lights groups) do
      UpgradeRepo.query!("""
      CREATE TABLE #{table} (
        id INTEGER PRIMARY KEY, source TEXT NOT NULL, extended_kelvin_range INTEGER NOT NULL,
        extended_min_kelvin INTEGER, actual_min_kelvin INTEGER, reported_min_kelvin INTEGER,
        metadata TEXT NOT NULL
      )
      """)
    end

    :ok
  end

  test "a house of matching controllers and groups shares one ordinary editable profile" do
    for _ <- 1..7 do
      insert("lights", metadata: @controller, actual: 2700, reported: 2000)
      insert("groups", actual: 2700, reported: 2000)
    end

    migrate()
    assert [profile] = UpgradeRepo.all(ExtendedWarmProfile)
    assert profile.name == "GLEDOPTO GL-C-008P"
    assert ExtendedWarmProfile.encoding(profile) == ExtendedWarm.defaults()

    for table <- ~w(lights groups) do
      assert ids(table) == List.duplicate(profile.id, 7)
    end

    assert {:ok, edited} =
             profile
             |> ExtendedWarmProfile.changeset(%{name: "Kitchen", bend: 0.01})
             |> UpgradeRepo.update()

    assert edited.bend == 0.01
    assert ids("lights") == ids("groups")
    assert UpgradeRepo.query!("PRAGMA foreign_key_check").rows == []
  end

  test "preserves the effective bands, not disabled, unsupported, or empty assignments" do
    insert("lights", source: "ha", actual: 2700, reported: 3000)
    insert("lights", reported: 2000)
    insert("lights", min: 1800, actual: 3000)
    insert("lights", enabled: false)
    insert("lights", source: "hue")
    insert("lights", min: 2800, actual: 2700)
    insert("lights", reported: 3000)
    insert("groups", reported: 3000)
    insert("groups", source: "ha", min: 1900, actual: 2600)
    insert("groups", enabled: false)
    migrate()

    profiles = UpgradeRepo.all(ExtendedWarmProfile)
    assert length(profiles) == 4
    bands = Map.new(profiles, &{&1.id, {&1.min_kelvin, &1.crossover_kelvin}})

    assert Enum.map(ids("lights"), &bands[&1]) ==
             [{2000, 2700}, {2000, 2700}, {1800, 3000}, nil, nil, nil, {2000, 3000}]

    assert Enum.map(ids("groups"), &bands[&1]) == [{2000, 3000}, {1900, 2600}, nil]
    assert Enum.all?(profiles, &(&1.name == "Warm #{&1.min_kelvin}-#{&1.crossover_kelvin}K"))
  end

  test "ambiguous models and the same model across multiple bands use distinct names" do
    insert("lights", metadata: %{"manufacturer" => "", "model" => " "}, min: 1700)
    insert("lights", metadata: @controller)
    insert("lights", metadata: @controller, min: 1900)
    insert("lights", metadata: @controller, min: 1800)
    insert("lights", metadata: %{@controller | "model" => "Another"}, min: 1800)
    migrate()

    assert UpgradeRepo.query!("SELECT name FROM extended_warm_profiles ORDER BY min_kelvin").rows ==
             [["Warm 1700-2700K"], ["Warm 1800-2700K"], ["Warm 1900-2700K"], ["Warm 2000-2700K"]]
  end

  test "an unsupported band stops the upgrade before the old settings are removed" do
    insert("lights", min: 2650, actual: 2700)
    insert("lights", min: 900, actual: 2700)
    insert("groups", min: 1700, actual: 7000)
    error = assert_raise RuntimeError, ~r/Unsupported extended-warm/, fn -> migrate() end
    assert error.message =~ "lights #1"
    assert error.message =~ "lights #2"
    assert error.message =~ "groups #1"

    assert UpgradeRepo.query!("SELECT extended_min_kelvin FROM lights ORDER BY id").rows == [
             [2650],
             [900]
           ]
  end

  test "the database rejects a zero-width band even outside a changeset" do
    insert("lights")
    migrate()

    assert {:error, _} =
             UpgradeRepo.query("UPDATE extended_warm_profiles SET crossover_kelvin = min_kelvin")
  end

  test "a fresh installation has no preconfigured profiles" do
    migrate()
    assert UpgradeRepo.all(ExtendedWarmProfile) == []
  end

  test "down restores extended settings from the assigned profile" do
    insert("lights", min: 1800, actual: 3000)
    insert("lights", enabled: false)
    insert("groups")
    migrate()

    assert :ok = Ecto.Migrator.down(UpgradeRepo, @version, CreateExtendedWarmProfiles, log: false)
    query = "SELECT extended_kelvin_range, extended_min_kelvin FROM "
    assert UpgradeRepo.query!(query <> "lights ORDER BY id").rows == [[1, 1800], [0, nil]]
    assert UpgradeRepo.query!(query <> "groups").rows == [[1, 2000]]
  end

  defp migrate do
    assert :ok = Ecto.Migrator.up(UpgradeRepo, @version, CreateExtendedWarmProfiles, log: false)
  end

  defp insert(table, opts \\ []) do
    UpgradeRepo.query!(
      """
      INSERT INTO #{table} (source, extended_kelvin_range, extended_min_kelvin, actual_min_kelvin,
        reported_min_kelvin, metadata) VALUES (?, ?, ?, ?, ?, ?)
      """,
      [
        Keyword.get(opts, :source, "z2m"),
        if(Keyword.get(opts, :enabled, true), do: 1, else: 0),
        opts[:min],
        opts[:actual],
        opts[:reported],
        Jason.encode!(opts[:metadata] || %{})
      ]
    )
  end

  defp ids(table) do
    UpgradeRepo.query!("SELECT extended_warm_profile_id FROM #{table} ORDER BY id").rows
    |> List.flatten()
  end
end
