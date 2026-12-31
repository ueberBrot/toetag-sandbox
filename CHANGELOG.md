# toetag

## 0.2.2

### Patch Changes

- Try the released action.

## 0.2.1

### Patch Changes

- The first release.

  - `toetag add` describes a change in a small file, so that branches do not conflict in the changelog. In a terminal, it asks for the packages, their bumps and the text.
  - `toetag status` shows the next version, and lets CI find branches without a change file.
  - `toetag version` sets the version, writes `CHANGELOG.md` and deletes the used files.
  - `toetag tag` and `toetag notes` create the Git tag and print the text of the release.
  - `toetag pre enter` and `toetag pre exit` start and end pre-releases such as `1.0.0-rc.0`.
  - A workspace can have one version for all packages, or own versions with one tag for each package.
  - The commands have `--json` for scripts and agents, and `toetag version` and `toetag tag` have `--dry-run`.
  - `toetag mcp` lets agents use the same commands through MCP.
  - `toetag init` sets up the GitHub action, which checks pull requests and makes the releases.
