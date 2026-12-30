#!/bin/sh
# ahem-sayless: reads trailers such as "Notify: @bob" from new commits on a branch and
# comments on exactly those commits, so that the people named get a notification.
# Needs git and a checkout (a shallow one will do), on GitHub also gh, on GitLab curl and jq. Settings come from AHEM_* variables,
# which action.yml and templates/ahem.yml set.
set -eu

ref=${AHEM_REF:-HEAD}
lookback=${AHEM_LOOKBACK:-7 days}
only=${AHEM_ONLY:-}
dry_run=${AHEM_DRY_RUN:-true}
limit=${AHEM_LIMIT:-20}
log_branch=${AHEM_LOG_BRANCH:-ahem-sayless}
track=${AHEM_TRACK:-90 days}
heal=${AHEM_AUTOHEAL_SHALLOW:-window}
forge=${AHEM_FORGE:-$([ -n "${GITLAB_CI:-}" ] && echo gitlab || echo github)}
marker='<!-- ahem-sayless:v1 -->'

say() { printf '%s\n' "$*"; }
fail() { printf 'ahem-sayless: %s\n' "$*" >&2; exit 2; }

case $dry_run in true | false) ;; *) fail "dry-run must be true or false, not '$dry_run'" ;; esac
git check-ref-format "refs/heads/$log_branch" || fail "not a branch name: $log_branch"
case $limit in '' | *[!0-9]*) fail "limit must be a number, not '$limit'" ;; esac
case $heal in window | full | never) ;; *) fail "autoheal-shallow must be window, full or never, not '$heal'" ;; esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- The two forges. Each offers the same five functions; everything below them is shared.
#   already_asked SHA    is our comment there?       author_of SHA          the author's username, if known
#   comment SHA FILE     post it, print its page     reactions_to ID SHA    "WHO REACTION" lines
#   our_comments         "ID SHA REACTIONS PAGE NAME,NAME" lines
case $forge in
  github)
    repo=${GITHUB_REPOSITORY:?set GITHUB_REPOSITORY to OWNER/REPO}
    bot=${AHEM_BOT:-github-actions[bot]}
    email="41898282+github-actions[bot]@users.noreply.github.com"
    remote=origin
    namechars='A-Za-z0-9-'

    already_asked() {
      gh api --paginate "repos/$repo/commits/$1/comments" --jq '.[] | select(.user.login == "'"$bot"'") | .body' > "$tmp/comments" < /dev/null ||
        fail "can't read the comments on $1, so stopping rather than asking twice"
      grep -qF "$marker" "$tmp/comments"
    }
    author_of() { gh api "repos/$repo/commits/$1" --jq '.author.login // ""' < /dev/null; }
    comment() { gh api "repos/$repo/commits/$1/comments" -f body="$(cat "$2")" --jq .html_url < /dev/null; }
    our_comments() {
      gh api --paginate "repos/$repo/comments?per_page=100" --jq '.[]
        | select(.user.login == "'"$bot"'" and (.body | startswith("'"$marker"'")))
        | [(.id | tostring), .commit_id, (.reactions.total_count | tostring), .html_url, ([.body | scan("@([A-Za-z0-9-]+)") | .[0]] | join(","))]
        | join(" ")' < /dev/null
    }
    reactions_to() { gh api --paginate "repos/$repo/comments/$1/reactions?per_page=100" --jq '.[] | .user.login + " " + .content' < /dev/null; }
    ;;
  gitlab)
    : "${CI_API_V4_URL:?}" "${CI_PROJECT_ID:?}" "${CI_PROJECT_PATH:?}" "${CI_SERVER_URL:?}" "${CI_SERVER_HOST:?}"
    graphql=${CI_API_GRAPHQL_URL:-$CI_SERVER_URL/api/graphql}
    [ -n "${AHEM_TOKEN:-}" ] || fail 'needs a project access token (api scope, Developer role): the job token can neither comment nor read reactions'
    namechars='A-Za-z0-9_.-'

    # The token goes in through stdin, so it shows up neither in the process list nor in the log.
    call() {
      printf 'header = "PRIVATE-TOKEN: %s"\n' "$AHEM_TOKEN" |
        curl --config - --fail-with-body --silent --show-error --max-time 60 -H 'Content-Type: application/json' "$@"
    }
    bot=$(call "$CI_API_V4_URL/user" | jq -er .username) || fail "GitLab doesn't accept the token"
    email="$bot@noreply.$CI_SERVER_HOST"
    # Not origin: the runner has put the job token there, and that one can't push.
    remote=$CI_SERVER_URL/$CI_PROJECT_PATH.git
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.$CI_SERVER_URL/.extraHeader
    GIT_CONFIG_VALUE_0="Authorization: Basic $(printf 'oauth2:%s' "$AHEM_TOKEN" | base64 | tr -d '\n')"
    export GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0

    # Everything about a commit in one query, kept in $tmp/gl/SHA: REST has no reactions for comments on commits.
    mkdir "$tmp/gl"
    load() {
      [ ! -e "$tmp/gl/$1" ] || return 0
      _after=null; : > "$tmp/pages"
      while :; do
        jq -n --arg p "$CI_PROJECT_PATH" --arg r "$1" --argjson a "$_after" '{variables: {p: $p, r: $r, a: $a}, query: "
          query($p: ID!, $r: String!, $a: String) { project(fullPath: $p) { repository { commit(ref: $r) {
            author { username }
            notes(after: $a) { pageInfo { hasNextPage endCursor }
              nodes { id body url system author { username } awardEmoji { nodes { name user { username } } } } } } } } }"}' > "$tmp/query"
        call --data @"$tmp/query" "$graphql" > "$tmp/page"
        # Without an answer we can't know whether someone was asked already, so stop instead of asking twice.
        jq -e '.errors == null and .data.project.repository.commit != null' "$tmp/page" > /dev/null ||
          fail "GitLab doesn't show commit $1 to $bot: $(jq -c '.errors // "not found"' "$tmp/page")"
        jq -c '.data.project.repository.commit' "$tmp/page" >> "$tmp/pages"
        [ "$(jq '.data.project.repository.commit.notes.pageInfo.hasNextPage' "$tmp/page")" = true ] || break
        _after=$(jq '.data.project.repository.commit.notes.pageInfo.endCursor' "$tmp/page")
      done
      jq -s --arg bot "$bot" --arg m "$marker" '{author: (.[0].author.username // ""), notes: [.[].notes.nodes[]
        | select((.system | not) and .author.username == $bot and (.body | startswith($m)))]}' "$tmp/pages" > "$tmp/gl/$1"
    }
    already_asked() { load "$1"; jq -e '.notes | length > 0' "$tmp/gl/$1" > /dev/null; }
    author_of() { load "$1"; jq -r .author "$tmp/gl/$1"; }
    comment() {
      jq -Rs '{note: .}' "$2" > "$tmp/note"
      call --data @"$tmp/note" "$CI_API_V4_URL/projects/$CI_PROJECT_ID/repository/commits/$1/comments" > "$tmp/posted" || { cat "$tmp/posted" >&2; return 1; }
      rm -f "$tmp/gl/$1"
      printf '%s\n' "$CI_SERVER_URL/$CI_PROJECT_PATH/-/commit/$1"
    }
    # GitLab has no list of all comments on commits, so this looks at every commit in the window that asks someone.
    our_comments() {
      while read -r _sha; do
        classify "$_sha"
        [ -s "$tmp/ack" ] || continue
        load "$_sha"
        jq -r --arg s "$_sha" '.notes[] | [.id, $s, (.awardEmoji.nodes | length | tostring), .url,
          ([.body | scan("@([A-Za-z0-9_][A-Za-z0-9_.-]*)") | .[0]] | join(","))] | join(" ")' "$tmp/gl/$_sha"
      done < "$tmp/tracked"
    }
    reactions_to() { jq -r --arg i "$1" '.notes[] | select(.id == $i) | .awardEmoji.nodes[] | .user.username + " " + .name' "$tmp/gl/$2"; }
    ;;
  *) fail "unknown forge: $forge" ;;
esac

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
    sed -nE "s/^([A-Za-z][A-Za-z0-9-]*):[[:space:]]+(@[$namechars]+([, ]+@[$namechars]+)*)[[:space:]]*\$/\\1 \\2/p" |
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

# A shallow checkout is healed as far as the window reaches. Only commits are fetched (tree:0), since the messages are
# all this needs, so it stays cheap in large repositories.
if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
  tip=$(git rev-parse "$ref^{commit}")
  # git counts "90 days" from now; the tip being older means that there is nothing in the window to fetch.
  if [ "$heal" = never ]; then say 'history: shallow, and autoheal-shallow is never; older commits stay unseen'
  elif [ "$heal" = full ]; then say 'history: shallow, fetching all commits'; git fetch -q --filter=tree:0 --unshallow "$remote" "$tip"
  elif [ -n "$(git log -1 --since="$track" --format=%H "$tip")" ]; then
    say "history: shallow, fetching the commits of the last $track"
    git fetch -q --filter=tree:0 --shallow-since="$track" "$remote" "$tip"
  fi || fail "can't fetch more history; check out more yourself (fetch-depth or GIT_DEPTH: 0), or set autoheal-shallow: never"
fi
git log --reverse --since="$track" --format=%H "$ref" > "$tmp/tracked"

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

  if already_asked "$sha"; then say "$short skipped: already asked"; continue; fi

  # Nobody needs to be told about their own commit.
  author=$(author_of "$sha")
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
    url=$(comment "$sha" "$tmp/body")
    say "$short commented: $url"
  fi
done < "$tmp/shas"
say "asked: $count comment(s)$([ "$dry_run" = true ] && printf ' (dry run, nothing posted)' || true)"

# --- What came back: one line per person and commit, read from the reactions to our own comments. ---
# The trailers say who was asked and how; the comment only says who was really addressed.
our_comments > "$tmp/asked"

: > "$tmp/status"; : > "$tmp/now"
while read -r id sha total url addressed; do
  grep -qx "$sha" "$tmp/tracked" || continue
  classify "$sha"
  # Only what was asked for is tracked. A plain mention is sent and forgotten.
  [ -s "$tmp/ack" ] || continue
  : > "$tmp/came"
  if [ "$total" -gt 0 ]; then
    reactions_to "$id" "$sha" > "$tmp/raw"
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
rc=0; git ls-remote --exit-code "$remote" "refs/heads/$log_branch" >/dev/null || rc=$?
case $rc in
  0) git fetch -q "$remote" "+refs/heads/$log_branch:$log"
    # A branch with files isn't ours, for example main after a typo in log-branch.
    [ -z "$(git ls-tree "$log")" ] || fail "the branch $log_branch holds files, so it isn't a record; choose another log-branch" ;;
  2) say "no record on $log_branch yet, starting one" ;;
  *) fail "can't read $log_branch from the forge" ;;
esac

# The last known state per person and commit.
: > "$tmp/last"
if git rev-parse -q --verify "$log" >/dev/null; then
  git log --reverse --format='%(trailers:key=Ahem-State,valueonly,separator=) %(trailers:key=Ahem-Person,valueonly,separator=) %(trailers:key=Ahem-Commit,valueonly,separator=)' "$log" > "$tmp/last"
fi

export GIT_AUTHOR_NAME="$bot" GIT_COMMITTER_NAME="$bot"
export GIT_AUTHOR_EMAIL="${AHEM_EMAIL:-$email}"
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
else
  # GitLab would start a pipeline for the branch; GitHub starts none for its own token.
  if [ "$forge" = gitlab ]; then set -- -o ci.skip; else set --; fi
  git push -q "$@" "$remote" "$log:refs/heads/$log_branch"; say "record: $new new entries on $log_branch"
fi
