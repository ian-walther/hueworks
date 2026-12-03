import Config

config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase

# Zone rules come from the tzdata version in mix.lock and change only with a release; the
# library would otherwise poll data.iana.org daily and rebuild its tables at run time.
config :tzdata, :autoupdate, :disabled

# Configure Ecto Repo
config :hueworks, Hueworks.Repo,
  database: Path.expand("../hueworks_#{config_env()}.db", __DIR__),
  pool_size: 5

config :hueworks,
  ecto_repos: [Hueworks.Repo],
  credentials_root: Path.expand("../priv/credentials", __DIR__),
  instance_name: Atom.to_string(config_env()),
  homekit_hap_module: Hueworks.HomeKit.HAP,
  homekit_port: 51_827,
  homekit_mdns_host: "hueworks",
  global_solar_config: %{
    latitude: nil,
    longitude: nil,
    timezone: "Etc/UTC"
  },
  advanced_debug_logging: false

config :mdns_lite,
  hosts: ["hueworks"],
  ipv4_only: true

# Configure Phoenix endpoint
config :hueworks, HueworksWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: HueworksWeb.ErrorHTML],
    layout: false
  ],
  pubsub_server: Hueworks.PubSub,
  live_view: [signing_salt: "hueworks_secret_salt"]

# Configure esbuild
config :esbuild,
  version: "0.17.11",
  hueworks: [
    args:
      ~w(js/app.js css/app.css --bundle --entry-names=[name] --target=es2017 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

# Configure logger
config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:bridge_type, :device_id, :request_id]

# Configure MIME types for credential uploads
config :mime, :types, %{
  "application/x-x509-ca-cert" => ["crt"],
  "application/x-pem-file" => ["pem"],
  "application/pkcs8" => ["key"]
}

# Import environment specific config
import_config "#{config_env()}.exs"
