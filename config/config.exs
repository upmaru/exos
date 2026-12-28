import Config

config :exos,
  namespace: ExOS,
  ecto_repos: [ExOS.Repo],
  generators: [timestamp_type: :utc_datetime_usec]

# Build the SQLite NIF from the locked Hex source instead of downloading a prebuilt
# binary. This also keeps Nix builds working inside the sandbox.
config :exqlite, force_build: true

config :exos, ExOS.Repo,
  journal_mode: :wal,
  synchronous: :full,
  foreign_keys: :on,
  default_transaction_mode: :immediate,
  busy_timeout: 5_000

# The gateway API serves JSON and Phoenix Channels only: no HTML, assets or sessions.
config :exos, ExOS.Web.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  # Bandit counts the header name and framing too. Let admission return a
  # typed refusal for an assertion one byte over its 20,480-byte limit.
  http: [http_1_options: [max_header_length: 21_000]],
  render_errors: [formats: [json: ExOS.Web.ErrorJSON], layout: false],
  pubsub_server: ExOS.PubSub,
  server: true

config :exos, ExOS.Admission,
  max_lifetime_ms: 300_000,
  skew_ms: 30_000,
  # Not before the packaged router and a provider passed upmaru/exos#71 together.
  streamed_bodies: false

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason

import_config "#{config_env()}.exs"
