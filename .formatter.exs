[
  import_deps: [:ecto, :ecto_sql, :phoenix],
  inputs: [
    "*.exs",
    "{bench,config,lib,test}/**/*.{ex,exs}",
    "priv/repo/migrations/*.exs",
    "nix/tests/provider/*.exs",
    "nix/tests/provider/{config,lib}/**/*.{ex,exs}"
  ]
]
