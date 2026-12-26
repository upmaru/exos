import Config

config :exos, ExOS.Repo,
  database: Path.join(System.tmp_dir!(), "exos-test-#{System.get_env("MIX_TEST_PARTITION")}.db"),
  pool: Ecto.Adapters.SQL.Sandbox,
  # Database cases run synchronously and share their owner's transaction
  # with the journal writer. Reuse one SQLite connection across owners so
  # a new writer cannot race the previous connection's sandbox rollback.
  # WAL snapshot and lock contention tests use separate on-disk repos.
  pool_size: 1

# Tests drive the endpoint in process; endpoint_test starts its own listener on a temporary socket.
config :exos, ExOS.Web.Endpoint,
  http: [ip: :loopback, port: 4002],
  secret_key_base: String.duplicate("exos-test-only-", 5),
  server: false

# Tests provision keys through ExOS.Gateway.Keys.put/1 instead of a seed file.
config :exos, :seed_file, nil

# Do not depend on the free space of the machine that runs the tests.
config :exos, ExOS.Journal.Retention, free_bytes: 0

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime
