#!/usr/bin/env bash
# Tests install.sh with local files. Usage: tests/install.sh <toetag program>
set -euo pipefail

real=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
root=$(cd "$(dirname "$0")/.." && pwd)
temp=$(cd "$(mktemp -d)" && pwd -P)
trap 'chmod -R u+w "$temp"; rm -rf "$temp"' EXIT
case $(uname -s)-$(uname -m) in
Darwin-*) system=macos-arm64 ;;
Linux-x86_64) system=linux-x86_64 ;;
*) system=linux-arm64 ;;
esac
archive=toetag-$system.tar.gz
version=$("$real" --version)
version=${version#toetag }
bin="$temp/a b/bin"
failed=0

sum() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# release <folder> [program]: makes the files of a release.
release() {
	mkdir -p "$temp/$1/in"
	cp "${2:-$real}" "$temp/$1/in/toetag"
	chmod 755 "$temp/$1/in/toetag"
	tar -czf "$temp/$1/$archive" -C "$temp/$1/in" toetag
	(cd "$temp/$1" && sum "$archive" >SHA256SUMS.txt)
}

# expect <name> <exit code> <text in the output> <command...>
expect() {
	local name=$1 code=$2 text=$3 got=0 out
	shift 3
	out=$("$@" 2>&1) || got=$?
	if [ "$got" != "$code" ] || [[ $out != *"$text"* ]]; then
		printf 'FAILED %s: code %s, output: %s\n' "$name" "$got" "$out"
		failed=1
	elif compgen -G "$bin/.toetag-*" >/dev/null; then
		printf 'FAILED %s: a temporary folder is left\n' "$name"
		failed=1
	else
		printf 'ok %s\n' "$name"
	fi
}

# shellcheck disable=SC2329 # `expect` runs these two.
install() { sh "$root/install.sh" --bin-dir "$bin" "$@"; }

# The rest of the PATH stays the same.
fake() {
	mkdir -p "$temp/fake-$1"
	cat >"$temp/fake-$1/$2"
	chmod 755 "$temp/fake-$1/$2"
}
# shellcheck disable=SC2329
with() {
	local folder=$1
	shift
	PATH="$temp/fake-$folder:$PATH" "$@"
}

printf '#!/bin/sh\necho toetag 0.0.0-old\n' >"$temp/old-program"
release good
release old "$temp/old-program"
release wrong
echo x >>"$temp/wrong/$archive"
release none
rm "$temp/none/$archive"
release nosum
echo "$(printf 'a%.0s' {1..64})  other.tar.gz" >"$temp/nosum/SHA256SUMS.txt"
release twice
cat "$temp/good/SHA256SUMS.txt" "$temp/good/SHA256SUMS.txt" >"$temp/twice/SHA256SUMS.txt"
printf '#!/bin/sh\nexit 126\n' >"$temp/broken-program"
release broken "$temp/broken-program"
release empty
tar -czf "$temp/empty/$archive" -C "$temp" old-program
(cd "$temp/empty" && sum "$archive" >SHA256SUMS.txt)

expect 'first install' 0 'installed toetag 0.0.0-old' install --from "$temp/old"
expect 'update' 0 "replaced toetag 0.0.0-old with $version" install --from "$temp/good"
expect 'same version' 0 "toetag $version is already installed" install --from "$temp/good"
for name in wrong:'does not have the checksum' none:"has no $archive" nosum:'has no checksum' twice:'has no checksum' broken:'does not start here' empty:'has no toetag' missing:'checksums of the release are missing'; do
	expect "refuses: ${name%%:*}" 1 "${name#*:}" install --from "$temp/${name%%:*}"
	cmp "$real" "$bin/toetag" || failed=1
done
expect 'refuses another version' 1 'has another version inside' install --from "$temp/good" --version 9.9.9
expect 'takes the version with a v' 0 'already installed' install --from "$temp/good" --version "v$version"
expect 'refuses a strange version' 1 'is not a version' install --version '../1.0.0'
expect 'refuses an unknown option' 1 'there is no option --nope' install --nope
expect 'refuses an option without a value' 1 '--from needs a value' install --from
expect 'shows the help' 0 'Installs or updates toetag.' install --help

fake windows uname <<<$'#!/bin/sh\necho MINGW64_NT'
expect 'refuses another system' 1 'no toetag for this system: MINGW64_NT' with windows install --from "$temp/good"
fake riscv uname <<<$'#!/bin/sh\n[ "$1" = -s ] && echo Linux || echo riscv64'
expect 'refuses another processor' 1 'no toetag for this processor: riscv64' with riscv install --from "$temp/good"

mkdir "$temp/links" && ln -s "$real" "$temp/links/toetag"
expect 'refuses a link' 1 'is a symbolic link' sh "$root/install.sh" --bin-dir "$temp/links" --from "$temp/good"
mkdir "$temp/locked" && chmod 555 "$temp/locked"
[ "$(id -u)" = 0 ] || expect 'refuses a locked folder' 1 "can't write to" sh "$root/install.sh" --bin-dir "$temp/locked/bin" --from "$temp/good"

# shellcheck disable=SC2329
from_other_folder() { (cd "$temp" && env CDPATH="$temp/other" sh "$root/install.sh" --bin-dir relative "$@"); }
mkdir -p "$temp/other/relative"
expect 'CDPATH does not change the folder' 0 "in $temp/relative" from_other_folder --from "$temp/good"

ln -s "$bin" "$temp/other-name"
# shellcheck disable=SC2329
quiet_with_link() { ! PATH="$temp/other-name:$PATH" install "$@" | grep 'another toetag'; }
expect 'knows its folder by another name' 0 '' quiet_with_link --from "$temp/good"

# A stop in the middle of the download, by the installer itself.
fake stop curl <<<$'#!/bin/sh\nkill -TERM $PPID\nsleep 1\nexit 1'
expect 'a stop changes nothing' 1 '' with stop install
cmp "$real" "$bin/toetag" || failed=1

# The addresses, without a network.
# shellcheck disable=SC2016 # The fake one expands them.
fake net curl <<<"$(printf '#!/bin/sh\nfor last; do :; done\necho "$last" >>"%s/asked"\nwhile [ "$1" != -o ]; do shift; done\ncp "%s/good/${last##*/}" "$2"\n' "$temp" "$temp")"
expect 'downloads the latest release' 0 'already installed' with net install
expect 'downloads one release' 0 'already installed' with net install --version "$version"
base=https://github.com/ueberBrot/toetag/releases
diff "$temp/asked" - <<<"$base/latest/download/SHA256SUMS.txt
$base/latest/download/$archive
$base/download/v$version/SHA256SUMS.txt
$base/download/v$version/$archive" || failed=1

# As in `curl … | sh`, with the default folder.
expect 'runs from a pipe' 0 'your shell does not find it yet' env HOME="$temp/home" sh -s -- --from "$temp/good" <"$root/install.sh"
cmp "$real" "$temp/home/.local/bin/toetag" || failed=1
# A script that is cut off does nothing.
lines=$(wc -l <"$root/install.sh")
for part in 20 100 $((lines - 1)); do
	head -n "$part" "$root/install.sh" | env HOME="$temp/cut" sh -s -- --from "$temp/good" >/dev/null 2>&1 || true
	[ ! -e "$temp/cut" ] || { echo "FAILED a script of $part lines did something" && failed=1; }
done

exit "$failed"
