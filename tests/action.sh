#!/usr/bin/env bash
# Tests action.sh with the real `gh`, against a small GitHub on this machine.
# Usage: tests/action.sh <toetag program>
set -euo pipefail

real=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
root=$(cd "$(dirname "$0")/.." && pwd)
temp=$(cd "$(mktemp -d)" && pwd -P)
server=
trap '[ -z "$server" ] || kill "$server"; rm -rf "$temp"' EXIT
failed=0
export HTTP_PROXY GIT_CONFIG_GLOBAL=$temp/gitconfig GIT_CONFIG_NOSYSTEM=1 GH_CONFIG_DIR=$temp/gh GH_HOST=github.localhost GH_PROMPT_DISABLED=1
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main
git config --global protocol.file.allow always
git config --global core.safecrlf false

check() {
	if [ "$2" = "$3" ]; then
		printf 'ok %s\n' "$1"
	else
		printf 'FAILED %s\n  got:    %s\n  wanted: %s\n  log:    %s\n' "$1" "$2" "$3" "$(tail -n 5 <<<"${log:-}")"
		failed=1
	fi
}
has() { if [[ $2 == *"$3"* ]]; then check "$1" x x; else check "$1" "$2" "… $3 …"; fi; }

# Starts a new repo and a new GitHub. The files come from the function $1.
start() {
	[ -z "$server" ] || kill "$server"
	rm -rf "$temp/repo" "$temp/work" "$temp/port" "$temp"/state*
	git init --quiet --bare "$temp/repo"
	git clone --quiet "$temp/repo" "$temp/work" 2>/dev/null
	(cd "$temp/work" && "$1" && push 'The first commit')
	python3 "$root/tests/github.py" "$temp/repo" "$temp/state" >"$temp/port" &
	server=$!
	until [ -s "$temp/port" ]; do sleep 0.05; done
	HTTP_PROXY=http://127.0.0.1:$(cat "$temp/port")
	: >"$temp/state.log"
}
push() { git add --all && git commit --quiet --allow-empty --message "$1" && git push --quiet origin HEAD; }
# shellcheck disable=SC2329 # `start` calls it.
one_package() {
	printf 'Package {\n    name: "demo"\n    version: "0.0.1"\n}\n' >package.blood
	printf 'blood pkg add github:me/demo@v0.0.1\n' >README.md
	echo same >other.txt
}
# shellcheck disable=SC2329 # `start` calls it.
mkdir_only() { mkdir lib && one_package && mv package.blood lib; }
change() { mkdir -p .toetag && printf -- '---\n"%s": %s\n---\n\n%s\n' "$2" "$3" "$4" >".toetag/$1.md"; }
work() { (cd "$temp/work" && git pull --quiet && "$@" && push "$*"); }
# As the button of the pull request.
merge() {
	work git merge --quiet --no-edit origin/toetag/release-main
	set_state '.pulls |= map(if .owner == "me" then .state = "closed" else . end)'
}
repo() { git -C "$temp/repo" "$@" 2>/dev/null || true; }
state() { jq -r "$1" "$temp/state"; }
set_state() {
	jq "$1" "$temp/state" >"$temp/state.new"
	mv "$temp/state.new" "$temp/state"
}

# run <event> [NAME=value...]: runs the action as in a workflow, for the commit `at` or the newest one.
# Around its own checkout there is one of the job, which must stay as it is.
at=HEAD
run() {
	local event=$1
	shift
	rm -rf "$temp/clone" "$temp/runner"
	mkdir "$temp/runner"
	git clone --quiet "$temp/repo" "$temp/clone"
	git clone --quiet "$temp/repo" "$temp/clone/.toetag-checkout"
	git -C "$temp/clone/.toetag-checkout" checkout --quiet --detach "$(repo rev-parse "$at")"
	: >"$temp/output"
	code=0
	log=$(cd / && env GITHUB_EVENT_NAME="$event" GITHUB_WORKSPACE="$temp/clone" GITHUB_REPOSITORY=me/demo GITHUB_REF_NAME=main \
		GITHUB_REF_TYPE=branch GITHUB_BASE_REF=main GITHUB_ACTION_PATH="$root" GITHUB_OUTPUT="$temp/output" RUNNER_TEMP="$temp/runner" \
		INPUT_TOKEN=secret INPUT_RELEASE=true INPUT_FILES='' INPUT_VERSION_SCRIPT='' INPUT_PROGRAM="$real" CHECKOUT_RESULT=success "$@" "$root/action.sh" 2>&1) || code=$?
	out=$(tr '\n' ' ' <"$temp/output")
	[ -z "$(ls -A "$temp/runner")" ] || check 'nothing is left' "$(ls -A "$temp/runner")" ''
	[ -z "$(git -C "$temp/clone" status --porcelain)" ] || check 'the checkout stays the same' changed same
	[[ $log != *secret* ]] || check 'the token is not in the log' "$log" ''
}
writes() { grep -cv '^GET' "$temp/state.log" || true; }

echo '# One package'
start one_package
run push
check 'nothing waits' "$code $out" '0 next=nothing '
check 'then nothing changes on GitHub' "$(writes)" 0

# shellcheck disable=SC2016 # It must not expand.
evil='Fix `a`. $(touch /tmp/toetag-pwned) "; exit 1; '\'' ##[error]x @me'
work change a demo patch "$evil"
run push
check 'a change opens a pull request' "$code $out" '0 next=version tags=v0.0.2 '
check 'its title and branches' "$(state '.pulls | map("\(.number) \(.title) \(.head) \(.base)") | join(",")')" '2 Release v0.0.2 toetag/release-main main'
has 'its text' "$(state '.pulls[0].body')" "# v0.0.2

### Patch Changes

- $evil"
check 'one commit on top of main' "$(repo log --format=%s main..toetag/release-main)" 'Release v0.0.2'
check 'the commit has only the files of the release' "$(repo diff --name-status main toetag/release-main | tr '\t\n' '  ')" \
	'D .toetag/a.md A CHANGELOG.md M README.md M package.blood '
check 'no text ran as a command' "$(ls /tmp/toetag-pwned 2>/dev/null || true)" ''
[[ $log != *'##['* ]] || check 'the log has no command' "$log" ''

old=$(repo rev-parse toetag/release-main)
run push
check 'a second run keeps the commit' "$code $(repo rev-parse toetag/release-main)" "0 $old"
check 'and the pull request' "$(state '.pulls | length')" 1

# A stranger has a branch with the same name.
set_state '.pulls = [{number: 1, state: "open", owner: "stranger", head: "toetag/release-main", base: "main", title: "x", body: "x"}] + .pulls'
work change b demo minor 'Add b.'
run push
check 'another change updates the pull request' "$code $(state '.pulls | map("\(.number) \(.title)") | join(",")')" '0 1 x,2 Release v0.1.0'
check 'its commit is new and on top of main' "$(repo log --format=%s main..toetag/release-main)" 'Release v0.1.0'

merge
run push INPUT_RELEASE=false
check 'after the merge, a release is due' "$code $out" '0 next=release tags=v0.1.0 '
check 'but does not start' "$(state '.releases | length')" 0

mkdir "$temp/dist"
echo one >"$temp/dist/one.tar.gz"
echo two >"$temp/dist/two.tar.gz"
run push INPUT_FILES="$temp/dist/##[none]-*"
check 'a file that is missing stops the release' "$code $(state '.releases | length')" '1 0'
echo x >"$temp/dist/a#b"
run push INPUT_FILES="$temp/dist/a#b"
has 'a file with a # is refused' "$code $log" 'has a # in its name'
rm "$temp/dist/a#b"
run push INPUT_FILES="$temp/dist/##[none]-*"
has 'and its name is no command in the log' "$log" 'dist/## [none]-*'
echo 'POST /repos/me/demo/upload 403' >"$temp/state.fail"
run push INPUT_FILES="$temp/dist/*.gz"
check 'an upload that fails leaves nothing' "$code $(state '.releases | length') $(repo tag)" '1 0 '
set_state '.releases = [{id: 50, draft: true, tag_name: "v0.1.0", assets: [], author: {login: "github-actions[bot]"}, target_commitish: ("a" * 40)}, {id: 51, draft: true, tag_name: "v0.1.0", assets: [], author: {login: "github-actions[bot]"}, target_commitish: "main"}]'
repo tag v2024.01 main~1
run push INPUT_FILES="$temp/dist/one.tar.gz"$'\n\n'"$temp/dist/*.gz"
repo tag --delete v2024.01 >/dev/null
check 'the next run creates the release' "$code $out" '0 next=release tags=v0.1.0 '
if [ "$(state '.releases[1].make_latest')" = false ]; then check 'a strange tag is not a later version' "$(state '.releases[1].make_latest')" ''; fi
check 'with all files, and without the old draft' "$(state '.releases | map("\(.id) \(.tag_name) \(.name) \(.draft) \(.prerelease) \([.assets[].name] | sort | join("+"))") | join(",")')" \
	"51 v0.1.0 null true null ,$(state '.releases[1].id') v0.1.0 v0.1.0 false false one.tar.gz+two.tar.gz"
check 'its text' "$(state '.releases[1].body')" "$(cd "$temp/clone" && "$real" notes)"
check 'its tag' "$(repo rev-parse v0.1.0)" "$(repo rev-parse main)"
run push
check 'the same run again does nothing' "$code $out $(state '.releases | length')" '0 next=nothing  2'

work touch new.txt
run push
check 'a later commit without a change does nothing' "$code $out" '0 next=nothing '

echo '# Pre-releases'
work "$real" pre enter rc
work change c demo patch 'Fix c.'
run push
check 'the next version is a pre-release' "$out" 'next=version tags=v0.1.1-rc.0 '
merge
run push
check 'it is not the latest one' "$code $(state '.releases[-1] | "\(.tag_name) \(.prerelease) \(.make_latest)"')" '0 v0.1.1-rc.0 true false'

echo '# Errors'
work change d demo patch 'Fix d.'
run push
merge
repo tag v0.1.1-rc.1 main~1
run push
check 'a tag on another commit stops the release' "$code" 1
has 'and says so' "$log" 'the tag v0.1.1-rc.1 is on another commit and has no GitHub release'
repo tag --force v0.1.1-rc.1 main >/dev/null
run push
check 'a tag without a release gets one' "$code $(state '.releases[-1].tag_name')" '0 v0.1.1-rc.1'
repo tag --delete v0.1.1-rc.1 >/dev/null
old=$(repo rev-parse main)
set_state '.releases |= map(select(.tag_name != "v0.1.1-rc.1"))'
work sh -c 'mkdir -p .github/workflows && echo x >.github/workflows/x.yml'
at=$old run push
has 'GitHub refuses a release for older workflows' "$code $log" 'the run for the newest commit can create it'
run push
check 'the newest commit gets it' "$code $out $(state '.releases[-1].tag_name')" '0 next=release tags=v0.1.1-rc.1  v0.1.1-rc.1'
echo 'POST /repos/me/demo/releases 403' >"$temp/state.fail"
set_state '.releases |= map(select(.tag_name != "v0.1.1-rc.1"))'
run push
has 'names the permission for a release' "$code $log" 'did not create the release v0.1.1-rc.1; the lines above say why. The job needs the permission "contents: write"'
run push
echo 'GET /repos/me/demo/releases/tags 403' >"$temp/state.fail"
run push
check 'an error of GitHub is no missing release' "$code $(state '.releases | length')" '1 4'
for wrong in GITHUB_EVENT_NAME=pull_request_target:'does not support the event pull_request_target' GITHUB_REF_TYPE=tag:'for a branch, not for a tag' 'GITHUB_REF_NAME=a"b:has characters that'; do
	run push "${wrong%%:*}"
	check "refuses ${wrong%%:*}" "$code" 1
	has 'and says why' "$log" "${wrong#*:}"
done
run push GITHUB_SERVER_URL=https://github.example
has 'the token goes only to github.com' "$code $log" 'works only on github.com'
run merge_group
check 'a merge queue passes' "$code" 0
work change e demo patch 'Fix e.'
set_state '.forbid_pulls = true | .pulls = []'
run push
has 'names the setting for pull requests' "$code $log" 'at https://github.com/me/demo/settings/actions, select "Allow GitHub Actions to create and approve pull requests"'
echo 'POST /repos/me/demo/pulls 403' >"$temp/state.fail"
run push
has 'names the permission for pull requests' "$code $log" 'does not have the permission "pull-requests: write"'
work change f demo patch 'Fix f.'
echo 'POST /repos/me/demo/git/trees 403' >"$temp/state.fail"
run push
has 'names the permission for the commit' "$code $log" 'does not have the permission "contents: write"'
run push INPUT_PROGRAM=nope/toetag
has 'names a program that is missing' "$code $log" 'there is no program nope/toetag'
run push CHECKOUT_RESULT=failure
has 'names the permission for the checkout' "$code $log" 'in a private repo the permission "contents: read"'
work sh -c 'printf nonsense >.toetag/bad.md'
run push
has 'a wrong change file stops it' "$code $log" '.toetag/bad.md does not start with a line ---'

echo '# An old release pull request'
start one_package
first=$(repo rev-parse main)
work change a demo patch 'Fix a.'
run push
old=$(repo rev-parse main)
work change b demo minor 'Add b.'
run push
new=$(repo rev-parse toetag/release-main)
at=$old run push
check 'a run for an old commit changes nothing' "$code $out $(state '.pulls | map(.title) | join(",")')" '0 next=nothing  Release v0.1.0'
check 'also not the branch' "$(repo rev-parse toetag/release-main)" "$new"
at=$first run push
check 'nor does it close the pull request' "$code $(state '.pulls | map(.state) | join(",")')" '0 open'
work rm .toetag/a.md .toetag/b.md
run push
check 'without changes, the pull request closes' "$code $out $(state '.pulls | map(.state) | join(",")')" '0 next=nothing  closed'
work change c demo patch 'Fix c.'
run push
check 'and the next change opens a new one' "$code $(state '.pulls | map("\(.state) \(.title)") | join(",")')" '0 closed Release v0.1.0,open Release v0.0.2'
work change e demo minor 'Add e.'
echo 'PATCH /repos/me/demo/git/refs 502' >"$temp/state.fail"
run push
check 'after another error, the pull request stays' "$code $(state '.pulls | map(.state) | join(",")')" '1 closed,open'
echo 'PATCH /repos/me/demo/git/refs 422' >"$temp/state.fail"
run push
check 'a branch that GitHub does not update gets a successor' "$code $(state '.pulls | map("\(.state) \(.title)") | join(",")')" '0 closed Release v0.1.0,closed Release v0.0.2,open Release v0.1.0'
check 'on top of main' "$(repo log --format=%s main..toetag/release-main)" 'Release v0.1.0'
work rm .toetag/e.md
run push
work change d demo patch 'Fix d.'
merge
run push
check 'a merge before the last update releases later' "$code $out $(state '.pulls[-1].title')" '0 next=version tags=v0.0.3  Release v0.0.3'
has 'with a warning' "$log" '::warning::v0.0.2 has no tag.'
repo tag v0.0.2 main~1
merge
repo tag v0.1.0 main~1
run push
check 'a lower version is not the latest one' "$code $(state '.releases[-1] | "\(.tag_name) \(.prerelease) \(.make_latest)"')" '0 v0.0.3 false false'

echo '# Pull requests'
start one_package
repo symbolic-ref HEAD refs/heads/work
(cd "$temp/work" && git checkout --quiet -b work && echo x >x && push x)
run pull_request INPUT_TOKEN=
check 'a change without a change file fails' "$code" 1
has 'and says what to do' "$log" 'run toetag add'
(cd "$temp/work" && change a demo patch x && push x)
run pull_request INPUT_TOKEN=
check 'with one, it passes' "$code $(wc -l <"$temp/state.log" | tr -d ' ')" '0 0'
(cd "$temp/work" && git rm --quiet .toetag/a.md && push x)
run pull_request INPUT_TOKEN= 'PULL_REQUEST_AUTHOR=dependabot[bot]'
check 'Dependabot needs none' "$code" 0
run pull_request INPUT_TOKEN= PULL_REQUEST_AUTHOR=me
check 'all others do' "$code" 1

echo '# Other files'
start one_package
work change a demo patch x
run push INPUT_VERSION_SCRIPT=$'cp package.blood copy.txt\n[ -z "${GH_TOKEN:-}${INPUT_TOKEN:-}" ]\nchmod 755 other.txt'
check 'the version script changes more' "$code $(repo show toetag/release-main:copy.txt | grep -c 0.0.2) $(repo ls-tree toetag/release-main other.txt | cut -c1-6)" '0 1 100755'
run push INPUT_VERSION_SCRIPT=$'false\ntrue'
check 'a version script that fails stops it' "$code" 1
run push INPUT_VERSION_SCRIPT='ln -sf package.blood other.txt'
check 'a link stays a link' "$code $(repo ls-tree toetag/release-main other.txt | cut -c1-6) $(repo show toetag/release-main:other.txt)" '0 120000 package.blood'
run push INPUT_VERSION_SCRIPT='printf "\377" >other.txt'
has 'a file that is no text is refused' "$code $log" 'the version script can only change text files'

start one_package
work sh -c 'echo "* text eol=crlf" >.gitattributes'
work change a demo patch x
run push
check 'the files are as Git has them' "$code $(repo diff --name-status main toetag/release-main | tr '\t\n' '  ')$(repo show toetag/release-main:README.md | tr '\r' R)" \
	'0 D .toetag/a.md A CHANGELOG.md M README.md M package.blood blood pkg add github:me/demo@v0.0.2'

echo '# A long text'
start one_package
work change a demo patch "$(head -c 70000 /dev/zero | tr '\0' x)"
run push
has 'the pull request has no text' "$code $(state '.pulls[0].body')" 'The text is too long for this page.'
merge
run push
check 'the release has it' "$code $(state '.releases[0].body | length > 70000')" '0 true'

echo '# Files of the repo and of the job'
start one_package
work change a demo patch x
run push
merge
run push INPUT_FILES=$'nothing.txt'
has 'names a file that is in none of them' "$code $log" 'there is no file nothing.txt for the release'
run push INPUT_FILES=$'other.*\nREADME.md\nREADME*'
check 'finds both' "$code $(state '.releases[0].assets | map(.name) | sort | join(",")')" '0 README.md,other.txt'
start mkdir_only
run push
has 'a repo without a package' "$code $log" 'there is no package.blood or workspace.blood in the root folder of the repo'

echo '# Several packages'
# shellcheck disable=SC2329 # `start` calls it.
workspace() {
	mkdir -p .toetag a b
	echo 'Workspace { members: ["*"] }' >workspace.blood
	echo '{"fixed": []}' >.toetag/config.json
	for name in a b; do printf 'Package {\n    name: "%s"\n    version: "0.1.0"\n}\n' "$name" >"$name/package.blood"; done
	change x a patch 'Fix a.'
	change y b minor 'Add b.'
}
start workspace
run push
check 'each package has a tag' "$code $out $(state '.pulls[0].title')" '0 next=version tags=a-v0.1.1 b-v0.2.0  Release a-v0.1.1, b-v0.2.0'
merge
run push INPUT_FILES="$temp/dist/one.tar.gz"
has 'the files can not be for both' "$code $log" 'the files can only be for one release'
# The first release is there, and then GitHub fails.
# shellcheck disable=SC2016 # The script expands them.
printf '#!/bin/sh\necho "$*" >>"%s/calls"\ncase "$*" in "release create b-"*) kill $PPID; exit 1 ;; esac\nexec "%s" "$@"\n' "$temp" "$(command -v gh)" >"$temp/dist/gh"
chmod 755 "$temp/dist/gh"
run push PATH="$temp/dist:$PATH"
check 'a stop between two releases' "$([ "$code" != 0 ] && echo stopped) $(state '.releases | map(.tag_name) | join(",")')" 'stopped a-v0.1.1'
echo 'GET /repos/me/demo/pulls 403' >"$temp/state.fail"
run push
check 'the next run creates only the missing one' "$code $out $(state '.releases | map(.tag_name) | join(",")')" '0 next=release tags=b-v0.2.0  a-v0.1.1,b-v0.2.0'
has 'an error after the release is only a warning' "$log" '::warning::The action could not look'
has 'with its own text' "$(state '.releases[1].body')" 'Add b.'

echo '# This repo'
# shellcheck disable=SC2329 # `start` calls it.
own_package() {
	mkdir -p .github src/cli
	cp "$root/package.blood" "$root/README.md" .
	cp "$root/.github/set-version.sh" .github/
	cp "$root/src/cli/args.blood" src/cli/
}
start own_package
work change a toetag minor 'Add a.'
run push INPUT_VERSION_SCRIPT=.github/set-version.sh
own=$(state '.pulls[0].title' | sed 's/^Release v//')
check 'the version script changes the program too' "$code $(repo diff --name-status main toetag/release-main | tr '\t\n' '  ')" \
	'0 D .toetag/a.md A CHANGELOG.md M package.blood M src/cli/args.blood '
has 'to the same version' "$(repo show toetag/release-main:src/cli/args.blood)" "version: \"toetag $own\""

echo '# The program'
version=$(sed -n 's/^    version: "\(.*\)"$/\1/p' "$root/package.blood")
mkdir -p "$temp/release" "$temp/net"
for system in macos-arm64 linux-arm64 linux-x86_64; do tar -czf "$temp/release/toetag-$system.tar.gz" -C "$(dirname "$real")" "$(basename "$real")"; done
(cd "$temp/release" && if command -v sha256sum >/dev/null; then sha256sum ./*.gz; else shasum -a 256 ./*.gz; fi | sed 's|\./||' >SHA256SUMS.txt)
# shellcheck disable=SC2016 # The fake one expands them.
printf '#!/bin/sh\nfor last; do :; done\necho "$last" >>"%s/asked"\nwhile [ "$1" != -o ]; do shift; done\ncp "%s/release/${last##*/}" "$2"\n' "$temp" "$temp" >"$temp/net/curl"
chmod 755 "$temp/net/curl"
run push INPUT_PROGRAM= PATH="$temp/net:$PATH"
check 'downloads one fixed release' "$code $(head -n 1 "$temp/asked")" "0 https://github.com/ueberBrot/toetag/releases/download/v$version/SHA256SUMS.txt"
for system in macos-arm64 linux-arm64 linux-x86_64; do echo x >>"$temp/release/toetag-$system.tar.gz"; done
run push INPUT_PROGRAM= PATH="$temp/net:$PATH"
has 'and checks it' "$code $log" 'does not have the checksum of the release'

exit "$failed"
