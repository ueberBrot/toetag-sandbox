#!/bin/sh
# Copies the version of package.blood into the program, which can't read that file.
set -eu
args=src/cli/args.blood
version=$(sed -n 's/^    version: "\(.*\)"$/\1/p' package.blood)
sed "s/version: \"toetag [^\"]*\"/version: \"toetag $version\"/" "$args" >"$args.new"
mv "$args.new" "$args"
grep -qF "version: \"toetag $version\"" "$args"
