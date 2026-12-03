defmodule Hueworks.AuditConfigBugHunt.Sqlite do
  @moduledoc false
  alias Exqlite.Sqlite3

  # A database at a given schema version, with a marker row naming its contents and enough
  # filler rows that damaging a run of pages leaves `schema_migrations` readable.
  def create_db!(path, versions, marker) do
    exec!(
      path,
      "CREATE TABLE schema_migrations (version BIGINT PRIMARY KEY, inserted_at TEXT); " <>
        Enum.map_join(versions, "", &"INSERT INTO schema_migrations VALUES (#{&1}, 'x'); ") <>
        "CREATE TABLE marker (value TEXT); INSERT INTO marker VALUES ('#{marker}'); " <>
        "CREATE TABLE filler (id INTEGER PRIMARY KEY, body TEXT); " <>
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) " <>
        "INSERT INTO filler SELECT i, hex(randomblob(400)) FROM n;"
    )
  end

  def exec!(path, sql) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      :ok = Sqlite3.execute(conn, sql)
    after
      Sqlite3.close(conn)
    end
  end

  # The marker of a snapshot, or nil when it cannot be read.
  def marker(path) do
    with {:ok, [[value]]} <- fetch(path, "SELECT value FROM marker") do
      value
    else
      _ -> nil
    end
  end

  # A snapshot an operator could restore from: SQLite's own integrity check passes.
  def sound?(path), do: fetch(path, "PRAGMA integrity_check") == {:ok, [["ok"]]}

  defp fetch(path, sql) do
    case Sqlite3.open(path, mode: :readonly) do
      {:ok, conn} ->
        try do
          with {:ok, statement} <- Sqlite3.prepare(conn, sql) do
            try do
              Sqlite3.fetch_all(conn, statement)
            after
              Sqlite3.release(conn, statement)
            end
          end
        after
          Sqlite3.close(conn)
        end

      error ->
        error
    end
  end

  # Zeroes 100 pages in the middle of the file and keeps its length, which is what a bad
  # sector or a torn copy leaves. `schema_migrations` lives on an early page and still reads.
  def damage_pages!(path) do
    size = File.stat!(path).size
    {:ok, io} = :file.open(path, [:read, :write, :binary])
    :ok = :file.pwrite(io, 100 * 4096, :binary.copy(<<0>>, 100 * 4096))
    :ok = :file.close(io)
    ^size = File.stat!(path).size
    :ok
  end
end

defmodule Hueworks.AuditConfigBugHunt.RepoA do
  def config, do: [database: Application.fetch_env!(:hueworks, :audit_cfg8_db_a)]
end

defmodule Hueworks.AuditConfigBugHunt.RepoB do
  def config, do: [database: Application.fetch_env!(:hueworks, :audit_cfg8_db_b)]
end

defmodule Hueworks.AuditConfigBugHunt.OnePendingSucceeds do
  # Version 1 applied, version 2 pending, and the run succeeds.
  def with_repo(repo, fun), do: {:ok, fun.(repo), []}
  def migrations(_repo), do: [{:up, 1, "applied"}, {:down, 2, "pending"}]
  def run(_repo, :up, all: true), do: [2]
end

defmodule Hueworks.AuditConfigBugHunt.OnePendingFails do
  # Version 1 applied, version 2 pending, and the run raises before committing anything.
  def with_repo(repo, fun), do: {:ok, fun.(repo), []}
  def migrations(_repo), do: [{:up, 1, "applied"}, {:down, 2, "pending"}]
  def run(_repo, :up, all: true), do: raise("pending migration failed")
end

defmodule Hueworks.AuditConfigBugHunt.OlderNumberedSucceeds do
  # A release whose one new migration is numbered below the newest applied one (a branch
  # merged late). It applies, so the database's MAX(version) does not move.
  def with_repo(repo, fun), do: {:ok, fun.(repo), []}
  def migrations(_repo), do: [{:down, 5, "merged_late"}, {:up, 10, "applied"}]

  def run(repo, :up, all: true) do
    repo.config()
    |> Keyword.fetch!(:database)
    |> Hueworks.AuditConfigBugHunt.Sqlite.exec!("INSERT INTO schema_migrations VALUES (5, 'x')")

    [5]
  end
end

defmodule Hueworks.AuditConfigBugHunt.NextReleaseSucceeds do
  # The release after that one: one new migration, which applies.
  def with_repo(repo, fun), do: {:ok, fun.(repo), []}

  def migrations(_repo),
    do: [{:up, 5, "merged_late"}, {:up, 10, "applied"}, {:down, 20, "next"}]

  def run(_repo, :up, all: true), do: [20]
end

defmodule Hueworks.AuditConfigSnapshotBugHuntTest do
  @moduledoc """
  Reviewer findings on the BH-CFG-2 fix (pre-migration snapshot reuse). Every test here is
  tagged `:bug_hunt` and excluded from the default run:

      mix test test/hueworks/audit_config_bug_hunt_test.exs --only bug_hunt

  Each test works on private temporary SQLite files and stub migrators; the test database
  is not touched.
  """

  use ExUnit.Case, async: false

  alias Hueworks.AuditConfigBugHunt.{
    NextReleaseSucceeds,
    OlderNumberedSucceeds,
    OnePendingFails,
    OnePendingSucceeds,
    RepoA,
    RepoB,
    Sqlite
  }

  alias Hueworks.Release

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "hueworks-audit-cfg8-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    db_a = Path.join(tmp_dir, "hueworks.db")
    db_b = Path.join(tmp_dir, "hueworks_copy.db")
    Application.put_env(:hueworks, :audit_cfg8_db_a, db_a)
    Application.put_env(:hueworks, :audit_cfg8_db_b, db_b)

    on_exit(fn ->
      Application.delete_env(:hueworks, :audit_cfg8_db_a)
      Application.delete_env(:hueworks, :audit_cfg8_db_b)
      File.rm_rf!(tmp_dir)
    end)

    {:ok, db_a: db_a, db_b: db_b, backup_dir: Path.join(tmp_dir, "backups")}
  end

  defp migrate(repo, migrator, backup_dir, timestamp) do
    Release.migrate_with_backup(
      repos: [repo],
      migrator: migrator,
      backup_dir: backup_dir,
      retention: 5,
      timestamp: timestamp
    )
  end

  defp snapshots(backup_dir) do
    backup_dir
    |> File.ls!()
    |> Enum.sort()
    |> Enum.map(&Path.join(backup_dir, &1))
  end

  defp markers(backup_dir), do: backup_dir |> snapshots() |> Enum.map(&Sqlite.marker/1)

  # Today `Release.existing_snapshot/3` reuses any `hueworks_pre_migration_*` file in the
  # backup directory whose MAX(schema_migrations.version) equals the live database's. File
  # names carry no database name, so a second database in the same directory (the README's
  # copied-database verification, run as a release) migrates with no snapshot of itself.
  test "a second database that shares the backup directory gets a snapshot of itself", %{
    db_a: db_a,
    db_b: db_b,
    backup_dir: backup_dir
  } do
    Sqlite.create_db!(db_a, [1], "database A")
    Sqlite.create_db!(db_b, [1], "database B")

    # Control: the first database's upgrade snapshots it.
    assert :ok = migrate(RepoA, OnePendingSucceeds, backup_dir, "20270101T000001")
    assert markers(backup_dir) == ["database A"]

    assert :ok = migrate(RepoB, OnePendingSucceeds, backup_dir, "20270101T000002")

    assert "database B" in markers(backup_dir),
           "no pre-migration snapshot holds database B; snapshots hold " <>
             inspect(markers(backup_dir))
  end

  # A restart after a failed run reuses the snapshot that run took (BH-CFG-2). Today the
  # reuse check reads only that snapshot's `schema_migrations`, so a snapshot whose other
  # pages are damaged is still reused and no sound snapshot is taken.
  test "a damaged snapshot is not the one a retried upgrade relies on", %{
    db_a: db_a,
    backup_dir: backup_dir
  } do
    Sqlite.create_db!(db_a, [1], "pre-upgrade")

    # Control (BH-CFG-2): two failed starts leave one snapshot, of the pre-upgrade database.
    assert_raise RuntimeError, fn ->
      migrate(RepoA, OnePendingFails, backup_dir, "20270101T000001")
    end

    assert_raise RuntimeError, fn ->
      migrate(RepoA, OnePendingFails, backup_dir, "20270101T000002")
    end

    assert [snapshot] = snapshots(backup_dir)
    assert Sqlite.marker(snapshot) == "pre-upgrade"
    assert Sqlite.sound?(snapshot)

    Sqlite.damage_pages!(snapshot)

    # Control: the damage is real, and the version the reuse check reads is still there.
    refute Sqlite.sound?(snapshot)
    assert {:ok, 1} = Hueworks.DatabaseMaintenance.schema_version(snapshot)

    assert_raise RuntimeError, fn ->
      migrate(RepoA, OnePendingFails, backup_dir, "20270101T000003")
    end

    sound = Enum.filter(snapshots(backup_dir), &Sqlite.sound?/1)

    assert Enum.map(sound, &Sqlite.marker/1) == ["pre-upgrade"],
           "no sound pre-migration snapshot of the pre-upgrade database exists; files: " <>
             inspect(Enum.map(snapshots(backup_dir), &Path.basename/1))
  end

  # A release can carry a migration numbered below the newest applied one. It applies and
  # MAX(version) does not move, so today the next upgrade finds the earlier release's
  # snapshot "at the same version" and takes none; the data written in between is in no
  # snapshot.
  test "an upgrade after a successful one takes its own snapshot", %{
    db_a: db_a,
    backup_dir: backup_dir
  } do
    Sqlite.create_db!(db_a, [10], "before release 2")

    # Control: release 2's upgrade snapshots the database it found.
    assert :ok = migrate(RepoA, OlderNumberedSucceeds, backup_dir, "20270101T000001")
    assert markers(backup_dir) == ["before release 2"]

    Sqlite.exec!(db_a, "UPDATE marker SET value = 'months of use after release 2'")

    assert :ok = migrate(RepoA, NextReleaseSucceeds, backup_dir, "20270701T000001")

    assert "months of use after release 2" in markers(backup_dir),
           "release 3's upgrade took no snapshot; snapshots hold " <> inspect(markers(backup_dir))
  end
end

defmodule Hueworks.AuditConfigForeignKeysBugHuntTest do
  @moduledoc """
  Reviewer findings on the BH-MIG-1 fix (`Hueworks.ForeignKeys.write/3`). Tagged
  `:bug_hunt` and excluded from the default run.
  """

  use Hueworks.DataCase, async: false

  alias Hueworks.Repo
  alias Hueworks.Schemas.{Area, ExternalScene, ExternalSceneMapping, Group}
  alias Hueworks.Util

  defp bridge! do
    insert_bridge!(%{
      type: :ha,
      name: "Home Assistant",
      host: "192.0.2.10:8123",
      credentials: %{"token" => "synthetic-token"}
    })
  end

  defp external_scene!(bridge) do
    Repo.insert!(%ExternalScene{
      bridge_id: bridge.id,
      source: :ha,
      source_id: "scene.evening",
      name: "Evening",
      enabled: true,
      metadata: %{}
    })
  end

  defp fields(changeset), do: changeset |> Util.changeset_errors() |> Enum.map(&elem(&1, 0))

  # SQLite names no constraint in a foreign-key error, and `ForeignKeys.write/3` puts every
  # such error on the one field its caller gives (`:scene_id` here). The mapping row has a
  # second parent, `external_scene_id`, which "Sync HA scenes" in another tab can delete.
  test "a mapping whose external scene is gone does not blame the HueWorks scene" do
    bridge = bridge!()
    area = Repo.insert!(%Area{name: "Living"})
    {:ok, scene} = Hueworks.Scenes.create_scene(%{name: "Movie", area_id: area.id})

    # Control (BH-MIG-1): a deleted HueWorks scene is reported on scene_id.
    gone_scene_target = external_scene!(bridge)
    {:ok, doomed} = Hueworks.Scenes.create_scene(%{name: "Doomed", area_id: area.id})
    Repo.delete!(doomed)

    assert {:error, changeset} =
             Hueworks.ExternalScenes.update_mapping(gone_scene_target, %{
               "scene_id" => Integer.to_string(doomed.id),
               "enabled" => "true"
             })

    assert {"scene_id", "does not exist"} in Util.changeset_errors(changeset)
    Repo.delete!(gone_scene_target)

    # The external scene is deleted after the page read it; the chosen scene still exists.
    external_scene = external_scene!(bridge)
    Repo.delete!(external_scene)

    for scene_id <- [Integer.to_string(scene.id), ""] do
      assert {:error, changeset} =
               Hueworks.ExternalScenes.update_mapping(external_scene, %{
                 "scene_id" => scene_id,
                 "enabled" => "true"
               })

      assert Repo.aggregate(ExternalSceneMapping, :count) == 0

      refute "scene_id" in fields(changeset),
             "with scene_id #{inspect(scene_id)} (an existing scene or none) the error is " <>
               inspect(Util.changeset_errors(changeset))
    end
  end

  # The same rule for a group: its changeset casts `canonical_group_id`, and a stale one is
  # reported on `:area_id`, the field `Groups` hands to `ForeignKeys.write/3`.
  test "a group with a stale canonical group does not blame its Area" do
    bridge = bridge!()
    area = Repo.insert!(%Area{name: "Living"})

    group =
      Repo.insert!(%Group{
        name: "Lamps",
        display_name: "Lamps",
        source: :ha,
        source_id: "light.lamps",
        bridge_id: bridge.id,
        area_id: area.id,
        metadata: %{}
      })

    # Control (BH-MIG-1): a deleted Area is reported on area_id.
    gone_area = Repo.insert!(%Area{name: "Gone"})
    Repo.delete!(gone_area)

    assert {:error, changeset} =
             Hueworks.Groups.update_display_name(group, %{area_id: gone_area.id})

    assert {"area_id", "does not exist"} in Util.changeset_errors(changeset)

    assert {:error, changeset} =
             Hueworks.Groups.update_display_name(group, %{canonical_group_id: 987_654})

    assert Repo.get!(Group, group.id).canonical_group_id == nil

    refute "area_id" in fields(changeset),
           "the group's Area exists, yet the error is " <>
             inspect(Util.changeset_errors(changeset))
  end
end
