# Project instructions

## Database migrations

Generate every new migration with `mix ecto.gen.migration <name>`. Keep Ecto's generated filename and UTC timestamp. Never hand-write, increment or renumber migration versions. Run `mix migrations.check` after generation and after integrating other branches. If versions collide, regenerate only the new, unapplied migration with the same command and transfer its changes. Preserve merged and deployed versions.

## Git Flow

Use `develop` for integration and `main` for released history. Before creating a branch, check existing branches, open PRs and concurrent work for overlap. When updating an existing PR, keep its branch and base unless the user requests a change.

- For features, routine fixes, documentation and OpenSpec changes, create `feature/<description>` from the latest `develop`. Push the feature branch and target `develop` in the PR.
- Start `release/<version>` from `develop` and `hotfix/<description>` from `main`. Target `main` first, then bring the released changes back to `develop`.

Use these names even when an agent defaults to a prefix such as `codex/` or `pi/`. Include the branch and PR base in handoffs. Leave merges, release tags and publication of releases to the user unless explicitly authorized.

## Pull requests

Open agent-authored pull requests as drafts while preparing the change. When the change is ready for hosted review, mark the PR ready yourself before starting the Greptile review loop. Respect a user request to keep a specific PR in draft. If Greptile does not start automatically, comment `@greptileai review`. Address actionable feedback, reply to and resolve review threads, and request another hosted review after fixes if Greptile is idle. Verify Greptile 5/5 on the current head, green CI, and zero unresolved threads before an authorized merge. Leave design proposals for the user to merge.

## Project coordination

Before choosing implementation work, use the `project-coordination` skill if installed from a trusted source. Always check the relevant OpenSpec tasks, dependencies and open pull requests for overlapping work. If the skill is unavailable, proceed using repository guidance and public evidence.

Keep task checkboxes and verification evidence in the repository that owns the work. After a confirmed merge or release, use the skill when available to refresh coordination records. Include only public information in branches, commits, pull requests, comments and shared logs.
