ExUnit.start(capture_log: true, exclude: [:incus_provider])
Ecto.Adapters.SQL.Sandbox.mode(ExOS.Repo, :manual)
