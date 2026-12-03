defmodule Hueworks.ConfigBootBugHunt.Sqlite do
  @moduledoc false
  alias Exqlite.Sqlite3

  def create_marker_db!(path, value) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      :ok = Sqlite3.execute(conn, "CREATE TABLE marker (value TEXT)")
      :ok = Sqlite3.execute(conn, "INSERT INTO marker VALUES ('#{value}')")
    after
      Sqlite3.close(conn)
    end
  end

  def set_marker!(path, value) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      :ok = Sqlite3.execute(conn, "UPDATE marker SET value = '#{value}'")
    after
      Sqlite3.close(conn)
    end
  end

  def marker(path) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)

    try do
      {:ok, statement} = Sqlite3.prepare(conn, "SELECT value FROM marker")
      {:ok, rows} = Sqlite3.fetch_all(conn, statement)
      :ok = Sqlite3.release(conn, statement)
      rows
    after
      Sqlite3.close(conn)
    end
  end
end

defmodule Hueworks.ConfigBootBugHunt.UpgradeRepo do
  # A separate repo over a private temporary file, so no shared database is touched.
  use Ecto.Repo, otp_app: :hueworks, adapter: Ecto.Adapters.SQLite3
end

defmodule Hueworks.ConfigBootBugHunt.CrashLoopRepo do
  def config, do: [database: Application.fetch_env!(:hueworks, :bug_hunt_release_db_path)]
end

defmodule Hueworks.ConfigBootBugHunt.HalfwayFailingMigrator do
  # Two migrations are pending. The first applies and commits, the second raises,
  # which is what a data-moving migration that meets unexpected rows does.
  def with_repo(repo, fun), do: {:ok, fun.(repo), []}
  def migrations(_repo), do: [{:down, 1, "first_pending"}, {:down, 2, "second_pending"}]

  def run(repo, :up, all: true) do
    repo.config()
    |> Keyword.fetch!(:database)
    |> Hueworks.ConfigBootBugHunt.Sqlite.set_marker!("half-migrated")

    raise "second pending migration failed"
  end
end

defmodule Hueworks.ConfigBootSettingsBugHuntTest do
  use Hueworks.DataCase, async: false

  alias Hueworks.AppSettings
  alias Hueworks.PresenceInputs
  alias Hueworks.Schemas.Area

  test "a blank default transition is answered with a result instead of a database error" do
    # Control: the same call with a number saves.
    assert {:ok, saved} =
             AppSettings.upsert_global(%{
               "latitude" => "40.7",
               "longitude" => "-74.0",
               "timezone" => "America/New_York",
               "default_transition_ms" => "250"
             })

    assert saved.default_transition_ms == 250

    # What General > "Default Transition (ms)" submits when the field is cleared.
    result =
      try do
        AppSettings.upsert_global(%{"default_transition_ms" => ""})
      rescue
        error -> {:raised, error.__struct__, Exception.message(error)}
      end

    assert match?({:ok, _}, result) or match?({:error, %Ecto.Changeset{}}, result),
           "expected {:ok, settings} or {:error, changeset}, got: #{inspect(result)}"
  end

  # Ian, 2026-11-29: Home Assistant and HomeKit settings do not need a location. Location
  # stays required whenever a location is what is being saved.
  test "integration settings save on an install with no location" do
    Hueworks.Repo.delete_all(Hueworks.Schemas.AppSetting)

    # Control: a location that is only half given is refused.
    assert {:error, _changeset} = Hueworks.AppSettings.upsert_global(%{latitude: 41.8781})

    assert {:ok, _saved} =
             Hueworks.AppSettings.upsert_global(%{homekit_bridge_name: "Den Bridge"})

    assert {:ok, _saved} =
             Hueworks.AppSettings.upsert_global(%{
               ha_export_mqtt_host: "mqtt.test",
               ha_export_discovery_prefix: "homeassistant"
             })

    saved = Hueworks.Repo.one!(Hueworks.Schemas.AppSetting)
    assert saved.homekit_bridge_name == "Den Bridge"
    assert saved.ha_export_mqtt_host == "mqtt.test"
    assert {saved.latitude, saved.longitude} == {nil, nil}
  end

  # BH-CFG-7 sends saves without a location through `AppSetting.changeset/2`, so BH-HAX-13's
  # discovery-prefix check must hold there too.
  test "a discovery prefix saved without a location is still checked" do
    Hueworks.Repo.delete_all(Hueworks.Schemas.AppSetting)

    assert {:error, changeset} =
             Hueworks.AppSettings.upsert_global(%{ha_export_discovery_prefix: "homeassistant/#"})

    assert {"ha_export_discovery_prefix", "must not contain + or #"} in Hueworks.Util.changeset_errors(
             changeset
           )
  end

  test "creating a Presence Input for a deleted Area returns a changeset error" do
    area = Repo.insert!(%Area{name: "Hallway"})

    # Control: the Area exists, so the insert succeeds.
    assert {:ok, _input} =
             PresenceInputs.create_input(area.id, %{
               name: "Motion",
               occupied: false,
               metadata: %{}
             })

    # The Area is deleted in another tab; this tab still shows its form.
    Repo.delete!(area)

    result =
      try do
        PresenceInputs.create_input(area.id, %{name: "Door", occupied: false, metadata: %{}})
      rescue
        error -> {:raised, error.__struct__}
      end

    assert {:error, %Ecto.Changeset{}} = result
  end

  # BH-MIG-1's other page actions: each takes a parent ID that another tab can delete.
  test "other page writes that name a deleted parent return a changeset error on its field" do
    alias Hueworks.Schemas.{ExternalScene, Group, Light, PicoDevice}

    bridge =
      insert_bridge!(%{
        type: :ha,
        name: "Home Assistant",
        host: "10.0.0.2:8123",
        credentials: %{"token" => "synthetic-token"}
      })

    gone_area = Repo.insert!(%Area{name: "Gone"})
    Repo.delete!(gone_area)

    assert {:error, changeset} =
             Hueworks.Scenes.create_scene(%{name: "Movie", area_id: gone_area.id})

    assert {"area_id", "does not exist"} in Hueworks.Util.changeset_errors(changeset)

    light =
      Repo.insert!(%Light{
        name: "Lamp",
        display_name: "Lamp",
        source: :ha,
        source_id: "light.lamp",
        bridge_id: bridge.id,
        metadata: %{}
      })

    assert {:error, changeset} =
             Hueworks.Lights.update_display_name(light, %{area_id: gone_area.id})

    assert {"area_id", "does not exist"} in Hueworks.Util.changeset_errors(changeset)

    group =
      Repo.insert!(%Group{
        name: "Lamps",
        display_name: "Lamps",
        source: :ha,
        source_id: "light.lamps",
        bridge_id: bridge.id,
        metadata: %{}
      })

    assert {:error, changeset} =
             Hueworks.Groups.update_display_name(group, %{area_id: gone_area.id})

    assert {"area_id", "does not exist"} in Hueworks.Util.changeset_errors(changeset)

    pico =
      Repo.insert!(%PicoDevice{
        bridge_id: bridge.id,
        source_id: "device-1",
        name: "Pico",
        hardware_profile: "5_button",
        metadata: %{},
        enabled: true
      })

    assert {:error, changeset} = Hueworks.Picos.set_device_area(pico, gone_area.id)
    assert {"area_id", "does not exist"} in Hueworks.Util.changeset_errors(changeset)

    area = Repo.insert!(%Area{name: "Living"})
    {:ok, scene} = Hueworks.Scenes.create_scene(%{name: "Gone soon", area_id: area.id})

    external_scene =
      Repo.insert!(%ExternalScene{
        bridge_id: bridge.id,
        source: :ha,
        source_id: "scene.evening",
        name: "Evening",
        enabled: true,
        metadata: %{}
      })

    Repo.delete!(scene)

    assert {:error, changeset} =
             Hueworks.ExternalScenes.update_mapping(external_scene, %{
               "scene_id" => Integer.to_string(scene.id),
               "enabled" => "true"
             })

    assert {"scene_id", "does not exist"} in Hueworks.Util.changeset_errors(changeset)
  end
end

defmodule Hueworks.ConfigBootUtilBugHuntTest do
  use ExUnit.Case, async: true

  alias Hueworks.Schemas.{Bridge, Light}
  alias Hueworks.Util

  test "changeset error helpers describe an invalid enum value instead of raising" do
    # Control: an ordinary validation error is formatted.
    missing_name = Light.changeset(%Light{}, %{source: "hue", source_id: "1", bridge_id: 1})
    assert {"name", "can't be blank"} in Util.changeset_errors(missing_name)

    bad_source =
      Light.changeset(%Light{}, %{source: "bogus", name: "Lamp", source_id: "1", bridge_id: 1})

    assert Keyword.has_key?(bad_source.errors, :source)

    listed =
      try do
        Util.changeset_errors(bad_source)
      rescue
        error -> {:raised, error.__struct__}
      end

    assert listed == [{"source", "is invalid"}]

    bad_type =
      Bridge.changeset(%Bridge{}, %{
        type: "bogus",
        name: "Hue",
        host: "192.0.2.1",
        credentials: %{}
      })

    formatted =
      try do
        Util.format_changeset_error(bad_type)
      rescue
        error -> {:raised, error.__struct__}
      end

    assert is_binary(formatted)
  end
end

defmodule Hueworks.ConfigBootRuntimeConfigBugHuntTest do
  use ExUnit.Case, async: false

  # The value shipped in .env.example. docker-compose.yml only checks that the variable is non-empty.
  @placeholder_secret "replace_me_with_mix_phx_gen_secret"

  @base_env %{
    "DATABASE_PATH" => "/tmp/hueworks-bug-hunt-runtime-config.db",
    "PHX_HOST" => "hueworks.test",
    "PHX_SCHEME" => "http",
    "PHX_URL_PORT" => nil,
    "PORT" => nil,
    "POOL_SIZE" => nil,
    "HOMEKIT_PORT" => nil
  }

  test "a SECRET_KEY_BASE too short for the session cookie store is rejected when the release boots" do
    # Control: this is what every browser request does with that secret. The endpoint's
    # session options are copied from lib/hueworks_web/endpoint.ex.
    session_opts =
      Plug.Session.init(
        store: :cookie,
        key: "_hueworks_key",
        signing_salt: "hueworks_salt",
        same_site: "Lax"
      )

    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:secret_key_base, @placeholder_secret)
      |> Plug.Session.call(session_opts)
      |> Plug.Conn.fetch_session()
      |> Plug.Conn.put_session("filter_session_id", "abc")

    assert_raise ArgumentError, ~r/at least 64 bytes/, fn ->
      Plug.Conn.send_resp(conn, 200, "ok")
    end

    result =
      with_env(Map.put(@base_env, "SECRET_KEY_BASE", @placeholder_secret), fn ->
        read_prod_runtime_config()
      end)

    assert {:rejected, message} = result
    assert message =~ "SECRET_KEY_BASE"
  end

  test "a non-numeric PHX_URL_PORT fails with a message that names the variable" do
    env = Map.put(@base_env, "SECRET_KEY_BASE", String.duplicate("s", 64))

    # Control: the neighbouring PHX_SCHEME check already names its variable.
    assert {:rejected, scheme_message} =
             with_env(Map.put(env, "PHX_SCHEME", "ftp"), fn -> read_prod_runtime_config() end)

    assert scheme_message =~ "PHX_SCHEME"

    assert {:rejected, message} =
             with_env(Map.put(env, "PHX_URL_PORT", "44e"), fn -> read_prod_runtime_config() end)

    assert message =~ "PHX_URL_PORT"
  end

  # Ian, 2026-11-29: a default install works when it is opened from another device on the
  # LAN, and other websites are still refused.
  test "the shipped default configuration accepts the live socket from a LAN address" do
    # .env.example ships PHX_HOST=localhost.
    env =
      @base_env
      |> Map.put("SECRET_KEY_BASE", String.duplicate("s", 64))
      |> Map.put("PHX_HOST", "localhost")

    assert {:accepted, config} = with_env(env, fn -> read_prod_runtime_config() end)
    endpoint = config |> Keyword.fetch!(:hueworks) |> Keyword.fetch!(HueworksWeb.Endpoint)
    accepted? = fn origin -> origin_accepted?(endpoint, origin) end

    # Controls: the configured host is accepted. Another website and a public address are
    # refused, even when the request arrives on that same name, as DNS rebinding makes it.
    assert accepted?.("http://localhost:4000")
    refute accepted?.("http://evil.example:4000")
    refute accepted?.("http://203.0.113.5:4000")
    refute accepted?.("http://hueworks.local.evil.example:4000")

    assert accepted?.("http://192.168.1.50:4000")
    assert accepted?.("http://10.0.0.5:4000")
    assert accepted?.("http://hueworks.local:4000")
  end

  # What Phoenix.Socket.Transport.check_origin/5 decides for each form of the option. The
  # request is taken to arrive on the origin's own host, which is what a browser sends.
  defp origin_accepted?(endpoint_config, origin) do
    uri = URI.parse(origin)

    socket_option =
      Enum.find_value(HueworksWeb.Endpoint.__sockets__(), fn {_path, _module, opts} ->
        opts |> Keyword.get(:websocket, []) |> List.wrap() |> option(:check_origin)
      end)

    option =
      if is_nil(socket_option),
        do: Keyword.get(endpoint_config, :check_origin, true),
        else: socket_option

    case option do
      false -> true
      true -> uri.host == endpoint_config[:url][:host]
      :conn -> true
      {module, function, args} -> apply(module, function, [uri | args])
      origins when is_list(origins) -> Enum.any?(origins, &origin_matches?(&1, uri))
    end
  end

  defp option(opts, key) when is_list(opts), do: if(Keyword.keyword?(opts), do: opts[key])

  defp origin_matches?(allowed, uri) do
    allowed_uri = URI.parse(allowed)

    host_matches? =
      case allowed_uri.host do
        "*." <> suffix -> String.ends_with?(uri.host, "." <> suffix)
        host -> host == uri.host
      end

    scheme_matches? = is_nil(allowed_uri.scheme) or allowed_uri.scheme == uri.scheme

    port_matches? =
      not String.contains?(allowed, ":" <> to_string(allowed_uri.port)) or
        allowed_uri.port == uri.port

    host_matches? and scheme_matches? and port_matches?
  end

  defp read_prod_runtime_config do
    try do
      {:accepted, Config.Reader.read!("config/runtime.exs", env: :prod)}
    rescue
      error -> {:rejected, Exception.message(error)}
    end
  end

  defp with_env(vars, fun) do
    previous = Map.new(vars, fn {key, _value} -> {key, System.get_env(key)} end)
    put_env(vars)

    try do
      fun.()
    after
      put_env(previous)
    end
  end

  defp put_env(vars) do
    Enum.each(vars, fn
      {key, nil} -> System.delete_env(key)
      {key, value} -> System.put_env(key, value)
    end)
  end
end

defmodule Hueworks.ConfigBootBackupBugHuntTest do
  use ExUnit.Case, async: false

  alias Hueworks.ConfigBootBugHunt.{CrashLoopRepo, HalfwayFailingMigrator, Sqlite}
  alias Hueworks.DatabaseMaintenance
  alias Hueworks.Release

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "hueworks-bug-hunt-backup-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    db_path = Path.join(tmp_dir, "hueworks.db")
    Sqlite.create_marker_db!(db_path, "pre-upgrade")
    Application.put_env(:hueworks, :bug_hunt_release_db_path, db_path)

    on_exit(fn ->
      Application.delete_env(:hueworks, :bug_hunt_release_db_path)
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir, db_path: db_path}
  end

  test "a restart loop on a failing migration keeps the snapshot taken before the upgrade began",
       %{tmp_dir: tmp_dir} do
    backup_dir = Path.join(tmp_dir, "backups")

    # One container start: docker/start.sh runs this, it raises, the container restarts.
    boot = fn attempt ->
      assert_raise RuntimeError, "second pending migration failed", fn ->
        Release.migrate_with_backup(
          repos: [CrashLoopRepo],
          migrator: HalfwayFailingMigrator,
          backup_dir: backup_dir,
          retention: 5,
          timestamp: "20270101T00000#{attempt}"
        )
      end
    end

    boot.(1)

    # Control: the first start snapshots the database as it was before any migration ran.
    first_snapshot = Path.join(backup_dir, "hueworks_pre_migration_20270101T000001.db")
    assert Sqlite.marker(first_snapshot) == [["pre-upgrade"]]

    Enum.each(2..6, boot)

    markers =
      backup_dir
      |> File.ls!()
      |> Enum.sort()
      |> Enum.map(&Sqlite.marker(Path.join(backup_dir, &1)))

    assert [["pre-upgrade"]] in markers,
           "no remaining snapshot holds the pre-upgrade database: #{inspect(markers)}"
  end

  test "a restart loop takes one snapshot per schema version, not one per start", %{
    tmp_dir: tmp_dir,
    db_path: db_path
  } do
    backup_dir = Path.join(tmp_dir, "backups")

    boot = fn migrator, attempt ->
      assert_raise RuntimeError, "second pending migration failed", fn ->
        Release.migrate_with_backup(
          repos: [CrashLoopRepo],
          migrator: migrator,
          backup_dir: backup_dir,
          retention: 5,
          timestamp: "20270101T00000#{attempt}"
        )
      end
    end

    Enum.each(1..4, &boot.(HalfwayFailingMigrator, &1))
    assert File.ls!(backup_dir) == ["hueworks_pre_migration_20270101T000001.db"]

    # The first pending migration has now committed: the schema version moved, so the next
    # start snapshots the half-migrated database once, beside the pre-upgrade one.
    {:ok, conn} = Exqlite.Sqlite3.open(db_path)

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY); " <>
          "INSERT INTO schema_migrations VALUES (1)"
      )

    :ok = Exqlite.Sqlite3.close(conn)

    Enum.each(5..6, &boot.(__MODULE__.OneAppliedMigrator, &1))

    assert Enum.sort(File.ls!(backup_dir)) == [
             "hueworks_pre_migration_20270101T000001.db",
             "hueworks_pre_migration_20270101T000005.db"
           ]
  end

  defmodule OneAppliedMigrator do
    def with_repo(repo, fun), do: {:ok, fun.(repo), []}
    def migrations(_repo), do: [{:up, 1, "first_pending"}, {:down, 2, "second_pending"}]
    def run(_repo, :up, all: true), do: raise("second pending migration failed")
  end

  test "restore rejects an empty backup file without touching the current database",
       %{tmp_dir: tmp_dir, db_path: db_path} do
    # Control: a non-empty file that is not SQLite is rejected.
    garbage_path = Path.join(tmp_dir, "hueworks_manual_20270101T000000.db")
    File.write!(garbage_path, "not a sqlite database")

    assert {:error, {:integrity_check_failed, _reason}} =
             DatabaseMaintenance.restore(db_path,
               backup_path: garbage_path,
               force: true,
               timestamp: "20270101T000100",
               active_check: fn -> false end
             )

    empty_path = Path.join(tmp_dir, "hueworks_manual_20270101T000200.db")
    File.write!(empty_path, "")

    result =
      DatabaseMaintenance.restore(db_path,
        backup_path: empty_path,
        force: true,
        timestamp: "20270101T000300",
        active_check: fn -> false end
      )

    assert {:error, _reason} = result
    assert Sqlite.marker(db_path) == [["pre-upgrade"]]
  end
end

defmodule Hueworks.ConfigBootMigrationBugHuntTest do
  use ExUnit.Case, async: false

  alias Hueworks.ConfigBootBugHunt.UpgradeRepo

  @before_version 20_260_416_230_000
  @migration_version 20_260_419_120_000
  @timestamp "2026-04-17 12:00:00"

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "hueworks_bug_hunt_upgrade_#{System.unique_integer([:positive])}.db"
      )

    start_supervised!({UpgradeRepo, database: path, pool_size: 1, log: false})

    conflict_option = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    on_exit(fn ->
      Code.put_compiler_option(:ignore_module_conflict, conflict_option)
      Enum.each(["", "-shm", "-wal"], &File.rm(path <> &1))
    end)

    migrate(@before_version)
    :ok
  end

  test "the multi-group Pico migration clears a binding that has no control groups left" do
    UpgradeRepo.query!(
      """
      INSERT INTO bridges (id, type, name, host, credentials, inserted_at, updated_at)
      VALUES (1, 'caseta', 'Caseta', '192.0.2.20', '{}', ?, ?)
      """,
      [@timestamp, @timestamp]
    )

    insert_pico(1, "{}")
    insert_pico(2, Jason.encode!(%{"control_groups" => [%{"id" => "g1"}, %{"id" => "g2"}]}))
    insert_button(1, 1, Jason.encode!(%{"target_kind" => "all_groups"}))
    insert_button(2, 2, Jason.encode!(%{"target_kind" => "all_groups"}))

    result =
      try do
        migrate(@migration_version)
        :migrated
      rescue
        error -> {:raised, Exception.message(error)}
      end

    assert result == :migrated

    %{rows: rows} =
      UpgradeRepo.query!("SELECT id, action_type, action_config FROM pico_buttons ORDER BY id")

    assert [[1, nil, _cleared], [2, "toggle", converted]] = rows

    assert Jason.decode!(converted) == %{
             "target_kind" => "control_groups",
             "target_ids" => ["g1", "g2"]
           }
  end

  defp migrate(version) do
    Ecto.Migrator.run(
      UpgradeRepo,
      Application.app_dir(:hueworks, "priv/repo/migrations"),
      :up,
      to: version,
      log: false,
      log_migrations_sql: false
    )
  end

  defp insert_pico(id, metadata) do
    UpgradeRepo.query!(
      """
      INSERT INTO pico_devices
        (id, bridge_id, source_id, name, hardware_profile, metadata, inserted_at, updated_at)
      VALUES (?, 1, ?, ?, 'five_button', ?, ?, ?)
      """,
      [id, "pico-#{id}", "Pico #{id}", metadata, @timestamp, @timestamp]
    )
  end

  defp insert_button(id, pico_device_id, action_config) do
    UpgradeRepo.query!(
      """
      INSERT INTO pico_buttons
        (id, pico_device_id, source_id, button_number, slot_index, action_type, action_config,
         inserted_at, updated_at)
      VALUES (?, ?, ?, 1, 0, 'toggle', ?, ?, ?)
      """,
      [id, pico_device_id, "button-#{id}", action_config, @timestamp, @timestamp]
    )
  end
end
