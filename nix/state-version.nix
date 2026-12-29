# The current version in the content of a state.json. See docs/state-versions.md.
lib: record: lib.foldl' lib.max 0 (map lib.toInt (lib.attrNames record))
