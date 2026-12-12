import Config

config :logger, level: :info

# Releases migrate the repository at start; the state directory must be private.
config :exos, migrate_on_start: true, require_private_state: true
