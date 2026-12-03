defmodule Hueworks.Release do
  @moduledoc """
  Release-time helpers for migrations and idempotent bridge bootstrap.
  """

  require Logger

  @app :hueworks
  @pre_migration_prefix "hueworks_pre_migration_"
  @manual_prefix "hueworks_manual_"
  @default_backup_retention 5

  def migrate, do: migrate_with_backup()

  def migrate_with_backup(opts \\ []) do
    load_app()
    migrator = Keyword.get(opts, :migrator, Ecto.Migrator)
    maintenance = Keyword.get(opts, :maintenance, Hueworks.DatabaseMaintenance)
    configured_repos = Keyword.get(opts, :repos, repos())

    for repo <- configured_repos do
      {:ok, _, _} =
        migrator.with_repo(repo, fn repo ->
          prune = maybe_backup_pending_migrations(repo, migrator, maintenance, opts)
          result = migrator.run(repo, :up, all: true)
          # Only after the run returns: a crash leaves the marker, so the restart reuses the
          # snapshot this run took, and a crash loop must not prune it either.
          _ = File.rm(Hueworks.DatabaseMaintenance.migration_marker_path(database_path(repo)))
          maybe_prune(maintenance, prune)
          result
        end)
    end

    :ok
  end

  def backup do
    load_app()

    Enum.each(repos(), fn repo ->
      db_path = database_path(repo)
      path = backup_path(db_path, @manual_prefix, timestamp(), backup_dir(db_path))

      case Hueworks.DatabaseMaintenance.backup(db_path, backup_path: path) do
        {:ok, backup_path} -> IO.puts("[hueworks] created database backup: #{backup_path}")
        {:error, reason} -> raise "database backup failed: #{inspect(reason)}"
      end
    end)

    :ok
  end

  def restore(backup_path, confirmation) when is_binary(backup_path) do
    load_app()

    if confirmation != "RESTORE" do
      raise "restore requires the exact confirmation value RESTORE"
    end

    case repos() do
      [repo] ->
        db_path = database_path(repo)

        case Hueworks.DatabaseMaintenance.restore(db_path,
               backup_path: backup_path,
               force: true
             ) do
          {:ok, result} ->
            IO.puts("[hueworks] restored database from: #{result.backup_path}")
            IO.puts("[hueworks] pre-restore recovery snapshot: #{result.recovery_path}")
            :ok

          {:error, reason} ->
            raise "database restore failed: #{inspect(reason)}"
        end

      configured_repos ->
        raise "release restore expects one repository, found #{length(configured_repos)}"
    end
  end

  def seed_bridges do
    load_app()

    path = Hueworks.BridgeSeeds.default_path()

    if File.regular?(path) do
      start_repos()

      case Hueworks.BridgeSeeds.seed_from_file(path) do
        {:ok, count} ->
          Logger.info("Seeded #{count} bridge definitions from #{path}")
          :ok

        {:error, reason} ->
          raise "Bridge seed failed from #{path}: #{inspect(reason)}"
      end
    else
      Logger.info("Bridge seed file not found at #{path}; skipping bridge bootstrap")
      :ok
    end
  end

  defp load_app do
    Application.load(@app)
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  # Returns what to prune once the migrations succeed, or nil when nothing was pending.
  defp maybe_backup_pending_migrations(repo, migrator, maintenance, opts) do
    migrations = migrator.migrations(repo)
    pending? = Enum.any?(migrations, fn {status, _version, _name} -> status == :down end)
    db_path = database_path(repo)

    if pending? and File.regular?(db_path) do
      dir = Keyword.get(opts, :backup_dir, backup_dir(db_path))
      retention = Keyword.get(opts, :retention, backup_retention())
      marker = Hueworks.DatabaseMaintenance.migration_marker_path(db_path)
      version = applied_version(migrations)

      case snapshot_of_failed_run(maintenance, marker, version) do
        {:ok, existing} ->
          Logger.info(
            "Reusing pre-migration database backup at #{existing}, taken by a migration run of this database that did not finish, at schema version #{inspect(version)}"
          )

        :none ->
          timestamp = Keyword.get_lazy(opts, :timestamp, &timestamp/0)
          path = backup_path(db_path, @pre_migration_prefix, timestamp, dir)

          case maintenance.backup(db_path, backup_path: path) do
            {:ok, backup_path} ->
              Logger.info("Created pre-migration database backup at #{backup_path}")
              write_marker(marker, backup_path, version)

            {:error, reason} ->
              raise "pre-migration backup failed; migrations were not run: #{inspect(reason)}"
          end
      end

      {dir, retention}
    end
  end

  defp applied_version(migrations) do
    migrations
    |> Enum.flat_map(fn
      {:up, version, _name} -> [version]
      _migration -> []
    end)
    |> Enum.max(fn -> nil end)
  end

  # A restart after a failed run of this database reuses the snapshot that run took, named
  # by the marker the run left beside the database, so a crash loop takes one snapshot per
  # failed schema version, not one per start: once a migration of the failed run has
  # committed, the version moves and the half-migrated database is snapshotted once more.
  # The snapshot is reused only while it exists and passes the integrity check; every other
  # upgrade (another database in the same directory, an upgrade after a successful one)
  # takes a fresh snapshot.
  defp snapshot_of_failed_run(maintenance, marker, version) do
    with {:ok, contents} <- File.read(marker),
         {:ok, %{"snapshot" => path, "version" => ^version}} when is_binary(path) <-
           Jason.decode(contents),
         true <- File.regular?(path),
         :ok <- maintenance.check_integrity(path) do
      {:ok, path}
    else
      _no_sound_snapshot -> :none
    end
  end

  # Written before the migrator runs, so it survives a crash; deleted when the run returns.
  defp write_marker(marker, snapshot_path, version) do
    case File.write(marker, Jason.encode!(%{"snapshot" => snapshot_path, "version" => version})) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Could not record the pre-migration snapshot at #{marker}: #{inspect(reason)}; a restart will take a new snapshot"
        )
    end
  end

  defp maybe_prune(_maintenance, nil), do: :ok

  defp maybe_prune(maintenance, {dir, retention}) do
    maybe_warn_prune_failure(maintenance.prune_backups(dir, @pre_migration_prefix, retention))
  end

  defp maybe_warn_prune_failure(:ok), do: :ok

  defp maybe_warn_prune_failure({:error, reason}) do
    Logger.warning(
      "Could not prune pre-migration database backups; continuing migration: #{inspect(reason)}"
    )
  end

  defp database_path(repo) do
    repo.config()
    |> Keyword.fetch!(:database)
    |> Path.expand()
  end

  defp backup_dir(db_path) do
    case System.get_env("DATABASE_BACKUP_DIR") do
      value when is_binary(value) and value != "" -> Path.expand(value)
      _value -> Path.join(Path.dirname(db_path), "backups")
    end
  end

  defp backup_retention do
    case Integer.parse(
           System.get_env("DATABASE_BACKUP_RETENTION", "#{@default_backup_retention}")
         ) do
      {retention, ""} when retention >= 1 -> retention
      _other -> @default_backup_retention
    end
  end

  defp backup_path(db_path, prefix, timestamp, dir) do
    extension = Path.extname(db_path)
    Path.join(dir, "#{prefix}#{timestamp}#{extension}")
  end

  defp timestamp do
    NaiveDateTime.utc_now()
    |> NaiveDateTime.truncate(:second)
    |> Calendar.strftime("%Y%m%dT%H%M%S")
  end

  defp start_repos do
    Enum.each([:crypto, :ssl, :telemetry, :ecto, :ecto_sql, :ecto_sqlite3], fn app ->
      {:ok, _started} = Application.ensure_all_started(app)
    end)

    Enum.each(repos(), fn repo ->
      case repo.start_link(pool_size: 2) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end)
  end
end
