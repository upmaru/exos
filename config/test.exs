import Config

config :exos, ExOS.Repo,
  database: Path.join(System.tmp_dir!(), "exos-test-#{System.get_env("MIX_TEST_PARTITION")}.db"),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 5

# Tests drive the endpoint in process; endpoint_test starts its own listener on a temporary socket.
config :exos, ExOS.Web.Endpoint,
  http: [ip: :loopback, port: 4002],
  secret_key_base: String.duplicate("exos-test-only-", 5),
  server: false

# Tests provision keys through ExOS.Gateway.Keys.put/1 instead of a seed file.
config :exos, :seed_file, nil

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime
