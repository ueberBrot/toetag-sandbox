# Working on toetag

Read `.agents/skills/blood/SKILL.md` before you change Blood code.

The code is in `src/`, with one folder for each domain. All of it has the namespace `toetag`. Tests are next to the code that they test, because Blood does not find tests outside `src/`. `src/testing/` has the demo packages for the tests, and the tests of the built program.

If users can notice your change, add a file for it: `blood run toetag.main -- add --bump patch --message "What changed."`

Do not edit the version or `CHANGELOG.md` by hand. `toetag version` writes them.

Do not commit symlinks. Blood refuses to install a package from a Git repository that contains one.

After a change of `install.sh`, `action.sh` or a command that they use, build the program and test them: `blood build --release -o /tmp/toetag && tests/install.sh /tmp/toetag && tests/action.sh /tmp/toetag`. This needs `gh`, `jq` and Python, but no network.
