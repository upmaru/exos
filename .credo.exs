%{
  configs: [
    %{
      name: "default",
      files: %{included: ["lib/", "test/", "config/", "priv/repo/"], excluded: []},
      strict: true,
      checks: %{
        # TODOs name the follow-up task that replaces each stub, so they stay visible but pass.
        extra: [{Credo.Check.Design.TagTODO, exit_status: 0}]
      }
    }
  ]
}
