import Config

# Build the SQLite NIF from the locked Hex source instead of downloading a prebuilt one.
config :exqlite, force_build: true

config :logger, level: :warning
