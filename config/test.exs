import Config

config :hueworks, Hueworks.Repo,
  database: Path.expand("../hueworks_test.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10,
  busy_timeout: 10_000

config :hueworks, HueworksWeb.Endpoint,
  url: [host: "localhost", port: 4002, scheme: "http"],
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "Op4X3hwzztmUBfFDqHCl+hQyyrxsOvL+BGEj1wTi3porxlsHiL3JFK9HH638hbC5",
  server: false

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime
# State restarts can outlive the sandbox owner. Only bootstrap tests opt in
# to a transport, using their own stubs rather than a real bridge client.
config :hueworks, :control_state_bootstrap_modules, []
config :hueworks, :control_executor_enabled, false
config :hueworks, :circadian_poll_enabled, false
config :hueworks, :circadian_poll_interval_ms, 60_000
config :hueworks, :ha_export_runtime_enabled, false
config :hueworks, :homekit_runtime_enabled, false
# Building a HomeKit config writes identity.json into the data path; keep it out of the project.
config :hueworks, :homekit_data_path, Path.join(System.tmp_dir!(), "hueworks-test-homekit")
config :hueworks, :import_refresh_enabled, false

config :mdns_lite,
  hosts: [],
  ipv4_only: true,
  skip_udp: true
