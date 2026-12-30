#!/bin/sh
# ahem-sayless: reads trailers such as "Notify: @bob" from new commits on a branch and
# comments on exactly those commits, so that the people named get a notification.
# Needs: git, gh, a full checkout. Settings come from AHEM_* variables (see action.yml).
set -eu

ref=${AHEM_REF:-HEAD}
lookback=${AHEM_LOOKBACK:-7 days}
only=${AHEM_ONLY:-}
dry_run=${AHEM_DRY_RUN:-true}
limit=${AHEM_LIMIT:-20}
bot=${AHEM_BOT:-github-actions[bot]}
log_branch=${AHEM_LOG_BRANCH:-ahem-sayless}
repo=${GITHUB_REPOSITORY:?set GITHUB_REPOSITORY to OWNER/REPO}
marker='<!-- ahem-sayless:v1 -->'

say() { printf '%s\n' "$*"; }
fail() { printf 'ahem-sayless: %s\n' "$*" >&2; exit 2; }

case $dry_run in true | false) ;; *) fail "dry-run must be true or false, not '$dry_run'" ;; esac
git check-ref-format "refs/heads/$log_branch" || fail "not a branch name: $log_branch"
case $limit in '' | *[!0-9]*) fail "limit must be a number, not '$limit'" ;; esac
[ "$(git rev-parse --is-shallow-repository)" = false ] || fail 'needs the full history (actions/checkout with fetch-depth: 0)'

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Both maps are "left: right" lines; # starts a comment.
lines() { printf '%s\n' "$1" | tr -d '\r' | sed -E 's/(^|[[:space:]])#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//; /^$/d; s/:[[:space:]]*([^:]*)$/ \1/'; }
once() { _t=$(cut -d' ' -f1 "$2" | sort | uniq -d | paste -sd ' ' -); [ -z "$_t" ] || fail "$1: listed twice: $_t"; }

# Which trailer keys count, and whether the person is asked for a reaction. Other keys are left alone.
lines "${AHEM_ASK_REACTION:-Notify: false
Sec-Ack-Request: true}" | tr '[:upper:]' '[:lower:]' > "$tmp/keys"
[ -s "$tmp/keys" ] || fail 'ask-reaction is empty'
bad=$(grep -vE '^[a-z][a-z0-9-]* (true|false)$' "$tmp/keys" || true)
[ -z "$bad" ] || fail "ask-reaction: expected \"Key: true\" or \"Key: false\", got: $bad"
once ask-reaction "$tmp/keys"

# The reactions that GitHub and GitLab have in common: all eight of GitHub's. "GITHUB GITLAB EMOJI"
common='+1 thumbsup 👍
-1 thumbsdown 👎
laugh smile 😄
hooray tada 🎉
confused confused 😕
heart heart ❤️
rocket rocket 🚀
eyes eyes 👀'
# Prints the GitHub name for a reaction written either way, or nothing. GitLab's skin tones count as the plain one.
plain() {
  _r=${1%_tone[1-5]}; [ "$_r" != ❤ ] || _r=❤️
  printf '%s\n' "$common" | awk -v r="$_r" '$1 == r || $2 == r || $3 == r { print $1; exit }'
}
emoji() { printf '%s\n' "$common" | awk -v r="$1" '$1 == r { print $3 }'; }

# What a reaction means. Stored as "GITHUB-NAME MEANING EMOJI".
lines "${AHEM_REACTIONS:-👍: acknowledged
👎: declined}" > "$tmp/lines"
[ -s "$tmp/lines" ] || fail 'reactions is empty'
while read -r sign meaning rest; do
  given=$sign; sign=$(plain "$sign")
  if [ -z "$sign" ]; then say "reactions: $given skipped, not on both GitHub and GitLab" >&2; continue; fi
  [ -z "$rest" ] || meaning="$meaning $rest"
  case $meaning in
    open) fail 'reactions: open is what ahem-sayless itself calls a request without a reaction' ;;
    '' | *[!a-z0-9-]*) fail "reactions: a meaning is one word in lower case, such as acknowledged, got: $meaning" ;;
  esac
  say "$sign $meaning $(emoji "$sign")"
done < "$tmp/lines" > "$tmp/reactions" || exit 2
once reactions "$tmp/reactions"
[ -s "$tmp/reactions" ] || fail 'reactions: none of these exist on both GitHub and GitLab'

asks() { awk -v k="$(printf %s "$1" | tr '[:upper:]' '[:lower:]')" '$1 == k { print $2 }' "$tmp/keys"; }

# Prints "KEY NAME" for every whole line "Key: @name" (also "@a, @b"). Unlike git's own parser this also finds
# trailers in the middle of a message, where squash merges leave them.
trailers() {
  git log -1 --format=%B "$1" | tr -d '\r' |
    sed -nE 's/^([A-Za-z][A-Za-z0-9-]*):[[:space:]]+(@[A-Za-z0-9][A-Za-z0-9-]*([, ]+@[A-Za-z0-9][A-Za-z0-9-]*)*)[[:space:]]*$/\1 \2/p' |
    while read -r _k _names; do
      for _n in $(printf %s "$_names" | tr ',' ' '); do say "$_k ${_n#@}"; done
    done
}

# Sorts the people named in a commit into $tmp/fyi (only told) and $tmp/ack (asked for a reaction).
classify() {
  : > "$tmp/ack"; : > "$tmp/fyi"
  trailers "$1" > "$tmp/trailers"
  while read -r k name; do
    case $(asks "$k") in
      false) say "$name" >> "$tmp/fyi" ;;
      true) say "$name" >> "$tmp/ack" ;;
    esac
  done < "$tmp/trailers"
}

names() { sort -fu "$1" | sed 's/^/@/' | paste -sd ' ' - | sed 's/ /, /g'; }

if [ -n "$only" ]; then
  git rev-parse -q --verify "$only^{commit}" > "$tmp/shas" || fail "no such commit: $only"
else
  git log --reverse --since="$lookback" --format=%H "$ref" > "$tmp/shas"
fi

: > "$tmp/seen"
count=0
while read -r sha; do
  short=$(git rev-parse --short "$sha")
  trailers "$sha" > "$tmp/trailers"
  [ -s "$tmp/trailers" ] || continue

  # A cherry-pick repeats author, date and message under a new ID.
  key=$(git log -1 --format='%ae|%at|%B' "$sha" | git hash-object --stdin)
  if grep -qx "$key" "$tmp/seen"; then say "$short skipped: copy of an earlier commit"; continue; fi
  say "$key" >> "$tmp/seen"

  classify "$sha"
  [ -s "$tmp/ack" ] || [ -s "$tmp/fyi" ] || continue

  gh api --paginate "repos/$repo/commits/$sha/comments" --jq '.[] | select(.user.login == "'"$bot"'") | .body' > "$tmp/comments" < /dev/null
  if grep -qF "$marker" "$tmp/comments"; then say "$short skipped: already asked"; continue; fi

  # Nobody needs to be told about their own commit.
  author=$(gh api "repos/$repo/commits/$sha" --jq '.author.login // ""' < /dev/null)
  for f in ack fyi; do
    if [ -n "$author" ] && grep -qixF "$author" "$tmp/$f"; then
      say "$short note: @$author is the author and isn't asked"
      grep -vixF "$author" "$tmp/$f" > "$tmp/x" || true
      mv "$tmp/x" "$tmp/$f"
    fi
  done
  # Someone who is asked to acknowledge isn't also informed.
  if [ -s "$tmp/ack" ]; then grep -vixFf "$tmp/ack" "$tmp/fyi" > "$tmp/x" || true; mv "$tmp/x" "$tmp/fyi"; fi
  [ -s "$tmp/ack" ] || [ -s "$tmp/fyi" ] || continue

  if [ "$count" -ge "$limit" ]; then say "$short postponed: limit of $limit comments per run reached"; continue; fi
  count=$((count + 1))

  # In a code span, an @name in the title notifies nobody.
  title=$(git log -1 --format=%s "$sha" | tr -d '`')
  {
    say "$marker"
    say "Ahem. \`$title\`"
    if [ -s "$tmp/ack" ]; then say; say "$(names "$tmp/ack"), please react to this comment: $(awk '{ printf "%s%s %s", (NR > 1 ? " · " : ""), $3, $2 }' "$tmp/reactions")"; fi
    if [ -s "$tmp/fyi" ]; then say; say "$(names "$tmp/fyi"), this is for your information. No reply needed."; fi
  } > "$tmp/body"

  if [ "$dry_run" = true ]; then
    say "$short would comment:"; sed 's/^/    /' "$tmp/body"
  else
    url=$(gh api "repos/$repo/commits/$sha/comments" -f body="$(cat "$tmp/body")" --jq .html_url < /dev/null)
    say "$short commented: $url"
  fi
done < "$tmp/shas"
say "asked: $count comment(s)$([ "$dry_run" = true ] && printf ' (dry run, nothing posted)' || true)"

# --- What came back: one line per person and commit, read from the reactions to our own comments. ---
# The trailers say who was asked and how; the comment only says who was really addressed.
gh api --paginate "repos/$repo/comments?per_page=100" --jq '.[]
  | select(.user.login == "'"$bot"'" and (.body | startswith("'"$marker"'")))
  | [(.id | tostring), .commit_id, (.reactions.total_count | tostring), .html_url, ([.body | scan("@([A-Za-z0-9-]+)") | .[0]] | join(","))]
  | join(" ")' > "$tmp/asked"

: > "$tmp/status"; : > "$tmp/now"
while read -r id sha total url addressed; do
  git cat-file -e "$sha^{commit}" 2>/dev/null || continue
  classify "$sha"
  # Only what was asked for is tracked. A plain mention is sent and forgotten.
  [ -s "$tmp/ack" ] || continue
  : > "$tmp/came"
  if [ "$total" -gt 0 ]; then
    gh api --paginate "repos/$repo/comments/$id/reactions?per_page=100" \
      --jq '.[] | .user.login + " " + .content' < /dev/null > "$tmp/raw"
    while read -r who what; do
      name=$(plain "$what")
      if [ -n "$name" ]; then say "$who $name"; fi
      # Only for the log: why a reaction doesn't show up in the record.
      if ! grep -qixF "$who" "$tmp/ack"; then say "$(git rev-parse --short "$sha") $what from $who ignored: wasn't asked" >&2
      elif [ -z "$name" ] || ! grep -q "^$name " "$tmp/reactions"; then say "$(git rev-parse --short "$sha") $what from $who ignored: has no meaning in the map" >&2
      fi
    done < "$tmp/raw" > "$tmp/came"
  fi
  title=$(git log -1 --format=%s "$sha" | tr -d '`\t')
  sort -fu "$tmp/ack" > "$tmp/people"
  while read -r name; do
    # Only the named person's reactions count, and only if the comment addressed them.
    case ",$(printf %s "$addressed" | tr '[:upper:]' '[:lower:]')," in
      *",$(printf %s "$name" | tr '[:upper:]' '[:lower:]'),"*) ;; *) continue ;;
    esac
    # The state is simply what is there now: every reaction of theirs that has a meaning, or open.
    state=$(awk -v n="$name" 'NR == FNR { if (tolower($1) == tolower(n)) has[$2] = 1; next }
      $1 in has { s = s (s ? "," : "") $2 } END { print (s ? s : "open") }' "$tmp/came" "$tmp/reactions")
    printf '%s\t%s\t%s\t%s\n' "$state" "$name" "$(git rev-parse --short "$sha")" "$title" >> "$tmp/status"
    say "$state $name $sha $url" >> "$tmp/now"
  done < "$tmp/people"
done < "$tmp/asked"

say; say 'status:'
if [ -s "$tmp/status" ]; then sort "$tmp/status"; else say 'no reactions asked for'; fi
if [ -n "${AHEM_STATUS_FILE:-}" ]; then sort "$tmp/status" > "$AHEM_STATUS_FILE"; fi
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    # No @ here: a summary shouldn't look like another request.
    sort "$tmp/status" | awk -F'\t' '$1 != s { s = $1; print "\n### " s "\n" } { print "- `" $4 "` (" $3 "), " $2 }'
  } >> "$GITHUB_STEP_SUMMARY"
fi

# --- The record: every state that differs from the last run becomes an empty commit on a branch of its own, and nothing is ever rewritten. ---
grep -q ' true$' "$tmp/keys" || exit 0
log=refs/ahem/log
git update-ref -d "$log" 2>/dev/null || true
rc=0; git ls-remote --exit-code origin "refs/heads/$log_branch" >/dev/null || rc=$?
case $rc in
  0) git fetch -q origin "+refs/heads/$log_branch:$log"
    # A branch with files isn't ours, for example main after a typo in log-branch.
    [ -z "$(git ls-tree "$log")" ] || fail "the branch $log_branch holds files, so it isn't a record; choose another log-branch" ;;
  2) say "no record on $log_branch yet, starting one" ;;
  *) fail "can't read $log_branch from origin" ;;
esac

# The last known state per person and commit.
: > "$tmp/last"
if git rev-parse -q --verify "$log" >/dev/null; then
  git log --reverse --format='%(trailers:key=Ahem-State,valueonly,separator=) %(trailers:key=Ahem-Person,valueonly,separator=) %(trailers:key=Ahem-Commit,valueonly,separator=)' "$log" > "$tmp/last"
fi

export GIT_AUTHOR_NAME="$bot" GIT_COMMITTER_NAME="$bot"
export GIT_AUTHOR_EMAIL="${AHEM_EMAIL:-41898282+github-actions[bot]@users.noreply.github.com}"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
empty=$(git mktree < /dev/null)
new=0
while read -r state name sha url; do
  last=$(awk -v n="$name" -v c="$sha" 'tolower($2) == tolower(n) && $3 == c { s = $1 } END { print s }' "$tmp/last")
  [ "$last" != "$state" ] || continue
  parent=$(git rev-parse -q --verify "$log" || true)
  # No @: the record must not look like a request.
  commit=$({
    say "$state: $name $(git rev-parse --short "$sha")"; say
    say "Ahem-State: $state"; say "Ahem-Person: $name"; say "Ahem-Commit: $sha"
    say "Ahem-Source: $url"
  } | git commit-tree "$empty" ${parent:+-p "$parent"})
  git update-ref "$log" "$commit"
  new=$((new + 1)); say "record: $state $name $(git rev-parse --short "$sha")"
done < "$tmp/now"

if [ "$new" -eq 0 ]; then say 'record: nothing new'
elif [ "$dry_run" = true ]; then say "record: $new new entries (dry run, not pushed)"
else git push -q origin "$log:refs/heads/$log_branch"; say "record: $new new entries on $log_branch"
fi
