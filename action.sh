#!/usr/bin/env bash
# The steps of action.yml. All texts from the repo stay data: they are never a part of a command.
set -euo pipefail

# So that no other program gets the token by accident.
token=$INPUT_TOKEN
unset INPUT_TOKEN
repo=repos/$GITHUB_REPOSITORY

github() { GH_TOKEN=$token GH_REPO=$GITHUB_REPOSITORY gh "$@"; }

# The log can show texts from strangers, so a line there must not start a command of GitHub Actions.
say() { printf 'toetag: %s\n' "${1//##[/## [}"; }

die() {
	say "$1" >&2
	exit 1
}

output() { printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"; }

# Like `github`, but an error says what to change if the job must not do this. `$1` is the permission.
github_with() {
	local permission=$1
	shift
	if github "$@" 2>"$temp/error"; then return; fi
	say "$(cat "$temp/error")" >&2
	case $(cat "$temp/error") in
	*'not permitted to create or approve pull requests'*)
		die "this repo does not let GitHub Actions create pull requests; at https://github.com/$GITHUB_REPOSITORY/settings/actions, select \"Allow GitHub Actions to create and approve pull requests\", then run this workflow again"
		;;
	*'Resource not accessible by '*)
		die "the token does not have the permission \"$permission: write\"; add it below \"permissions\" of this job in the workflow, or to your own token if the input \"token\" has one"
		;;
	esac
	return 1
}

install_toetag() {
	if [ -n "$INPUT_PROGRAM" ]; then
		[ -x "$INPUT_PROGRAM" ] || die "there is no program $INPUT_PROGRAM"
		program=$(cd "$(dirname "$INPUT_PROGRAM")" && pwd)/$(basename "$INPUT_PROGRAM")
		return
	fi
	# This commit of the action always uses the same release.
	local version
	version=$(sed -n 's/^    version: "\(.*\)"$/\1/p' "$GITHUB_ACTION_PATH/package.blood")
	sh "$GITHUB_ACTION_PATH/install.sh" --version "$version" --bin-dir "$temp/bin" >/dev/null
	program=$temp/bin/toetag
}

# A text for GitHub, which takes only 65,536 characters in a pull request and 125,000 in a release.
write_notes() {
	local tag=$1 limit=$2 file=$3
	"$program" notes "$tag" >"$file"
	if [ "$(wc -c <"$file")" -gt "$limit" ]; then
		printf 'The text is too long for this page. See CHANGELOG.md at %s.\n' "$tag" >"$file"
	fi
}

# Creates one signed commit on `branch` with all changes in the checkout, on top of the current commit.
commit_changes() {
	local branch=$1 title=$2
	local mode status path tree commit old answer
	git add --all
	tree=$(git write-tree)
	old=$(github_with contents api "$repo/git/matching-refs/heads/$branch" --jq ".[] | select(.ref == \"refs/heads/$branch\") | .object.sha")
	if [ -n "$old" ] && [ "$(github api "$repo/git/commits/$old" --jq '.tree.sha + " " + (.parents | map(.sha) | join(" "))')" = "$tree $head" ]; then
		say "the branch $branch is up to date"
		return
	fi

	while IFS=' ' read -r -d '' _ mode _ _ status && IFS= read -r -d '' path; do
		if [ "$status" = D ]; then
			jq -n --arg path "$path" '{$path, mode: "100644", type: "blob", sha: null}'
		else
			# As Git has it, because a setting such as `eol=crlf` changes the file on the disk.
			git cat-file blob ":$path" >"$temp/blob"
			jq -n --arg path "$path" --arg mode "$mode" --rawfile content "$temp/blob" '{$path, $mode, type: "blob", $content}'
		fi
	done < <(git diff --cached --raw --no-renames --no-abbrev -z HEAD) |
		jq -s --arg base "$(git rev-parse "$head^{tree}")" '{base_tree: $base, tree: .}' >"$temp/tree.json"

	# The API takes only text files, so make sure that nothing changed on the way.
	answer=$(github_with contents api "$repo/git/trees" --input "$temp/tree.json" --jq .sha)
	[ "$answer" = "$tree" ] ||
		die 'GitHub got other files than toetag wrote; the version script can only change text files'
	# Without an author, GitHub signs the commit for the owner of the token.
	commit=$(github_with contents api "$repo/git/commits" -f "message=$title" -f "tree=$tree" -f "parents[]=$head" --jq .sha)
	# In one step, because GitHub closes a pull request without a commit.
	if [ -n "$old" ]; then
		if answer=$(github api -X PATCH "$repo/git/refs/heads/$branch" -f "sha=$commit" -F force=true --silent 2>&1); then return; fi
		# If a workflow file changed on the way, GitHub can refuse this for the token of a workflow. A rule
		# of the repo can forbid it too.
		[[ $answer =~ \(HTTP\ (403|404|422)\) && $answer != *'rate limit'* ]] || die "GitHub did not update the branch $branch: $answer; run this workflow again"
		github api -X DELETE "$repo/git/refs/heads/$branch" --silent || die "GitHub refuses to update the branch $branch; delete it, then run this workflow again"
		say "GitHub refused to update the branch $branch, so a new one with a new pull request takes its place"
		close_pull_request
	fi
	github_with contents api "$repo/git/refs" -f "ref=refs/heads/$branch" -f "sha=$commit" --silent
}

# The number of the open pull request, or nothing. With the owner in `head`, one from a fork can't
# take its place.
find_pull_request() {
	github_with pull-requests api -X GET "$repo/pulls" -f state=open -f "base=$GITHUB_REF_NAME" -f "head=${GITHUB_REPOSITORY%%/*}:$branch" --jq '.[0].number // empty'
}

open_pull_request() {
	local title body=$temp/body.md number tag
	title="Release ${tags// /, }"
	[ ${#title} -le 200 ] || title='Release the next versions'
	commit_changes "$branch" "$title"

	# shellcheck disable=SC2016 # The backticks are Markdown.
	printf 'Merge this pull request to release `%s`. Until then, each new change on `%s` updates it.\n' "${tags// /\`, \`}" "$GITHUB_REF_NAME" >"$body"
	for tag in $tags; do
		write_notes "$tag" 60000 "$temp/notes.md"
		if [ $(($(wc -c <"$body") + $(wc -c <"$temp/notes.md"))) -gt 60000 ]; then
			printf '\nThe rest of the text is too long for this page. See the changed files.\n' >>"$body"
			break
		fi
		{ printf '\n# %s\n\n' "$tag" && cat "$temp/notes.md"; } >>"$body"
	done

	number=$(find_pull_request)
	if [ -n "$number" ]; then
		github_with pull-requests api -X PATCH "$repo/pulls/$number" -f "title=$title" -F "body=@$body" --silent
		say "updated the pull request $number: $title"
	else
		number=$(github_with pull-requests api "$repo/pulls" -f "title=$title" -f "head=$branch" -f "base=$GITHUB_REF_NAME" -F "body=@$body" --jq .number)
		say "opened the pull request $number: $title"
	fi
}

# So that nobody can merge a release that is not up to date.
close_pull_request() {
	local number
	number=$(find_pull_request) || return 1
	[ -n "$number" ] || return 0
	github_with pull-requests api -X PATCH "$repo/pulls/$number" -f state=closed --silent || return 1
	say "closed the pull request $number"
}

# A run for an old commit must not touch the pull request. The run for the newest one does it.
is_newest() {
	local newest
	newest=$(github api "$repo/git/ref/heads/$GITHUB_REF_NAME" --jq .object.sha) || die "GitHub did not give the newest commit of $GITHUB_REF_NAME"
	[ "$newest" = "$head" ]
}

has_release() {
	# This does not find drafts.
	local answer
	if answer=$(github api "$repo/releases/tags/$1" --silent 2>&1); then return 0; fi
	[[ $answer == *'(HTTP 404)'* ]] || die "GitHub did not answer: $answer"
	return 1
}

create_release() {
	local tag=$1 options=(--target "$head") draft drafts highest
	if git rev-parse --verify --quiet "refs/tags/$tag" >/dev/null; then options+=(--verify-tag); fi
	# GitHub shows the release that came last as the latest one, also if it has a lower version.
	highest=$({ git tag --list "${tag%v*}v*" | grep -xE "${tag%v*}v(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}" || true; echo "$tag"; } | sort -V | tail -n 1)
	if [[ $tag =~ v[0-9]+\.[0-9]+\.[0-9]+- ]]; then
		options+=(--prerelease --latest=false)
	elif [ "$highest" != "$tag" ]; then
		options+=(--latest=false)
	fi
	# An interrupted run can leave a draft. Those of other tools name a branch, not a commit.
	drafts=$(github api --paginate "$repo/releases" --jq ".[] | select(.draft and .tag_name == \"$tag\" and .author.login == \"github-actions[bot]\" and (.target_commitish | test(\"^[0-9a-f]{40}$\"))) | .id")
	for draft in $drafts; do
		github api -X DELETE "$repo/releases/$draft" --silent
	done
	write_notes "$tag" 120000 "$temp/notes.md"
	# With files, `gh` makes a draft, uploads them, and then makes the release public.
	if github release create "$tag" --title "$tag" --notes-file "$temp/notes.md" "${options[@]}" ${files[@]+"${files[@]}"}; then
		say "created the release $tag"
	elif is_newest; then
		die "GitHub did not create the release $tag; the lines above say why. The job needs the permission \"contents: write\". If it has that, run this workflow again"
	else
		die "GitHub did not create the release $tag. If files in .github/workflows changed on the default branch since this commit, GitHub refuses it here, but the run for the newest commit can create it. If changes wait there already, create the release by hand for $head, with its text and files. In all other cases, run this one again"
	fi
}

find_files() {
	local line path places
	files=()
	: >"$temp/files"
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		# The repo has files too, if the job has no checkout of its own.
		if [[ $line == /* ]]; then places=("$line"); else places=("$GITHUB_WORKSPACE/$line" "$checkout/$line"); fi
		compgen -G "${places[0]}" >>"$temp/files" || compgen -G "${places[${#places[@]} - 1]}" >>"$temp/files" || die "there is no file $line for the release"
	done <<<"$1"
	# Two patterns can find the same file.
	while IFS= read -r path; do
		# For `gh`, a label comes behind it.
		[[ $path != *'#'* ]] || die "the file $path for the release has a # in its name; rename it"
		files+=("$path")
	done < <(sort -u "$temp/files")
}

check_pull_request() {
	if [ "${PULL_REQUEST_AUTHOR:-}" = 'dependabot[bot]' ]; then
		say 'a pull request of Dependabot needs no change file'
		return
	fi
	"$program" status --since "origin/$GITHUB_BASE_REF"
}

release() {
	[ "$GITHUB_REF_TYPE" = branch ] || die 'run this action for a branch, not for a tag'
	[[ $GITHUB_REF_NAME =~ ^[A-Za-z0-9._/-]+$ ]] || die "the branch name $GITHUB_REF_NAME has characters that this action does not support"
	head=$(git rev-parse HEAD)
	branch=toetag/release-$GITHUB_REF_NAME

	local before after tag at
	before=$("$program" tag --list 2>/dev/null) || before=
	"$program" version
	after=$("$program" tag --list)
	if [ "$before" != "$after" ]; then
		for tag in $before; do
			git rev-parse --verify --quiet "refs/tags/$tag" >/dev/null ||
				printf '::warning::%s has no tag. If its run stopped or was canceled, run it again. If you merged its pull request before this action added the newest changes, the next release creates it or replaces it.\n' "$tag"
		done
		if ! is_newest; then
			say "there is a newer commit on $GITHUB_REF_NAME, and its run updates the pull request; if it has no run, start this workflow by hand"
			output next nothing
			return
		fi
		if [ -n "$INPUT_VERSION_SCRIPT" ]; then bash -euo pipefail -c "$INPUT_VERSION_SCRIPT"; fi
		tags=$(new_words "$after" "$before")
		open_pull_request
		output next version
		output tags "$tags"
		return
	fi

	tags=
	for tag in $after; do
		has_release "$tag" && continue
		at=$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}" || true)
		[ -z "$at" ] || [ "$at" = "$head" ] || die "the tag $tag is on another commit and has no GitHub release; create it with: gh release create $tag --verify-tag --notes \"\$(toetag notes $tag)\""
		tags="$tags $tag"
	done
	tags=${tags# }
	if [ -z "$tags" ]; then
		say 'there is nothing to release'
		output next nothing
	elif [ "$INPUT_RELEASE" = true ]; then
		find_files "$INPUT_FILES"
		[[ ${#files[@]} -eq 0 || $tags != *' '* ]] || die "the files can only be for one release, but there are more: $tags"
		for tag in $tags; do create_release "$tag"; done
	else
		say "a release is due: $tags"
	fi
	if [ -n "$tags" ]; then
		output next release
		output tags "$tags"
	fi
	(if is_newest; then close_pull_request; fi) || if [ -n "$tags" ]; then
		printf '::warning::The action could not look for an old release pull request.\n'
	else
		exit 1
	fi
}

# The lines of the first text that are not in the second one, with spaces between them.
new_words() {
	local word words=
	for word in $1; do grep -qxF -- "$word" <<<"$2" || words="$words $word"; done
	printf '%s' "${words# }"
}

clean_up() {
	cd /
	rm -rf "$temp" "$checkout"
}

checkout=$GITHUB_WORKSPACE/.toetag-checkout
temp=$(mktemp -d "$RUNNER_TEMP/toetag-XXXXXX")
trap clean_up EXIT
# Without this, `gh` could send the token of another server to github.com.
[ "${GITHUB_SERVER_URL:-https://github.com}" = https://github.com ] || die 'this action works only on github.com'
cd "$GITHUB_WORKSPACE"
install_toetag
[ "$CHECKOUT_RESULT" = success ] && [ -e "$checkout/.git" ] ||
	die 'the checkout failed, and the lines above say why; it needs Git 2.18 or later, and in a private repo the permission "contents: read"'
cd "$checkout"
[ -e package.blood ] || [ -e workspace.blood ] || die 'there is no package.blood or workspace.blood in the root folder of the repo; the action works only for a package or a workspace there'

case $GITHUB_EVENT_NAME in
pull_request) check_pull_request ;;
push | schedule | workflow_dispatch) release ;;
merge_group) say 'nothing to do: each pull request in the queue had its own check' ;;
# `pull_request_target` would run with the rights of the repo on the files of a stranger.
*) die "this action does not support the event $GITHUB_EVENT_NAME; use pull_request and push" ;;
esac
