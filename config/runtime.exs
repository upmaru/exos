import Config

if config_env() == :prod do
  state_directory = System.get_env("EXOS_STATE_DIRECTORY", "/var/lib/exos")

  config :exos, ExOS.Repo,
    database: System.get_env("EXOS_DATABASE_PATH", Path.join(state_directory, "exos.db")),
    pool_size: String.to_integer(System.get_env("EXOS_POOL_SIZE", "5"))

  config :exos, ExOS.Journal.Spool, directory: Path.join(state_directory, "spool")

  # Journal limits for this host. ExOS.Journal.Retention has the defaults.
  limits =
    for {variable, limit, unit} <- [
          {"EXOS_JOURNAL_CONTENT_MIB", :content_bytes, 1_048_576},
          {"EXOS_JOURNAL_CONTENT_DAYS", :content_age_ms, 86_400_000},
          {"EXOS_JOURNAL_METADATA_DAYS", :metadata_age_ms, 86_400_000},
          {"EXOS_JOURNAL_FREE_MIB", :free_bytes, 1_048_576}
        ],
        value = System.get_env(variable),
        do: {limit, String.to_integer(value) * unit}

  config :exos, ExOS.Journal.Retention, limits

  # The policy mode and its issuer. ExOS.Policy.Store takes the host from the seed, and
  # refuses every policy if one of the two is missing or wrong. The host may also name the
  # file with its document.
  mode = System.get_env("EXOS_POLICY_MODE")
  issuer = System.get_env("EXOS_POLICY_ISSUER")
  file = System.get_env("EXOS_POLICY_FILE")

  if mode || issuer || file do
    mode = Map.get(%{"baseline" => :baseline, "standalone" => :standalone}, mode, :unknown)
    delivery = if file, do: [file: file, report: "/run/exos/policy.json"], else: []
    config :exos, ExOS.Policy.Store, [mode: mode, issuer: issuer] ++ delivery
  end

  # NixOS sets this if an enabled provider has `uploadMiB`.
  config :exos, ExOS.Admission, streamed_bodies: System.get_env("EXOS_STREAMED_BODIES") == "true"

  # The router and the VZ guest bridge reach ExOS core on this Unix socket only.
  config :exos, ExOS.Web.Endpoint,
    http: [ip: {:local, System.get_env("EXOS_HTTP_SOCKET", "/run/exos/http.sock")}, port: 0],
    # No cookies or sessions are issued, so a per-boot secret is sufficient.
    secret_key_base: Base.encode64(:crypto.strong_rand_bytes(48))

  # NixOS lists the enabled providers here. A host without the directory has none.
  config :exos, ExOS.Providers,
    directory: System.get_env("EXOS_PROVIDERS_DIRECTORY", "/etc/exos/providers.d")

  # The appliance seed provisions the host identity and gateway public keys. systemd passes
  # it as a credential; without one, admission answers keys_unavailable.
  seed_file =
    System.get_env("EXOS_SEED_FILE") ||
      case System.get_env("CREDENTIALS_DIRECTORY") do
        nil -> "/etc/exos/seed.json"
        directory -> Path.join(directory, "seed.json")
      end

  config :exos, :seed_file, seed_file
  credential = System.get_env("CREDENTIALS_DIRECTORY")

  key_path =
    System.get_env("EXOS_CHECKPOINT_KEY_FILE") ||
      (credential && File.exists?(Path.join(credential, "checkpoint.der")) &&
         Path.join(credential, "checkpoint.der"))

  config :exos, :checkpoint_key_file, key_path || nil
end
