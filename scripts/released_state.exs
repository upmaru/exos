# Compares each state.json of this checkout with the one in the tag of the latest release.
# A line of a release must stay as it is: hosts have state of that version. The tests cannot
# see this, because they know only their own checkout. CI fetches the tags before.
#
#     elixir scripts/released_state.exs
#
# See docs/state-versions.md.

git = fn arguments ->
  case System.cmd("git", arguments) do
    {output, 0} -> output
    {_, status} -> raise "git #{Enum.join(arguments, " ")} ended with status #{status}"
  end
end

# Git names the files from here.
File.cd!(String.trim_trailing(git.(~w(rev-parse --show-toplevel)), "\n"))

# 1.0.0-rc.1 comes before 1.0.0.
newest = ~w(-c versionsort.suffix=- tag --list v[0-9]* --sort=-version:refname)

case String.split(git.(newest), "\n", trim: true) do
  [] ->
    IO.puts("There is no release tag, so there is nothing to compare.")

  [tag | _] ->
    files =
      for file <- String.split(git.(["ls-tree", "-r", "--name-only", "--full-tree", tag]), "\n"),
          # `state.json` or `<name>.state.json`, and no other file that ends like it.
          String.ends_with?("." <> Path.basename(file), ".state.json"),
          do: file

    problems =
      for file <- files,
          current = if(File.exists?(file), do: JSON.decode!(File.read!(file)), else: %{}),
          {version, digest} <- JSON.decode!(git.(["show", "#{tag}:#{file}"])),
          current[version] != digest do
        what = if current[version], do: "changed", else: "missing"
        "#{file}: version #{version} of #{tag} is #{what}. Restore it and add the next number."
      end

    Enum.each(problems, &IO.puts(:stderr, &1))
    if problems != [], do: System.halt(1)
    IO.puts("The state versions of #{tag} are unchanged in #{length(files)} files.")
end
