# The current version in a state.json. See docs/state-versions.md.
lib: file: lib.foldl' lib.max 0 (map lib.toInt (lib.attrNames (lib.importJSON file)))
