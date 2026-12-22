import Config

config :exos, migrate_on_start: true

config :exos, ExOS.Repo,
  database: Path.expand("../.integration/dev/exos.db", __DIR__),
  pool_size: 5

config :exos, ExOS.Web.Endpoint,
  http: [ip: {:local, Path.expand("../.integration/dev/http.sock", __DIR__)}, port: 0],
  secret_key_base: String.duplicate("exos-dev-only-", 5),
  debug_errors: false

config :exos, :seed_file, Path.expand("../.integration/dev/seed.json", __DIR__)

config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime
