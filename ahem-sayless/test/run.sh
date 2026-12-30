#!/bin/sh
# Runs ahem.sh against a scratch repository and a fake gh that keeps comments in files.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd); t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir "$t/bin" "$t/store" "$t/store.thumbs"; export STORE="$t/store" GITHUB_REPOSITORY=o/r; PATH="$t/bin:$PATH"
cat > "$t/bin/gh" <<'G'
#!/bin/sh
body=; path=; for a; do case $a in repos/*) path=$a ;; body=*) body=${a#body=} ;; esac; done
case $path in
  */reactions*) id=${path%/reactions*}; cat "$STORE.thumbs/${id##*/}" 2>/dev/null || true ;;
  repos/o/r/comments*) for f in "$STORE"/*; do [ -e "$f" ] || continue; s=${f##*/}; k=0; [ ! -e "$STORE.thumbs/$s" ] || k=$(wc -l < "$STORE.thumbs/$s" | tr -d ' ')
      echo "$s $s $k url/$s $(grep -oE '@[A-Za-z0-9-]+' "$f" | tr -d @ | paste -sd, -)"; done ;;
  */comments) sha=${path%/comments}; sha=${sha##*/}
    if [ -n "$body" ]; then printf '%s\n' "$body" >> "$STORE/$sha"; echo "url/$sha"; else cat "$STORE/$sha" 2>/dev/null || true; fi ;;
  *) echo "${FAKE_AUTHOR:-}" ;;
esac
G
chmod +x "$t/bin/gh"; git init -q -b main "$t/r"; cd "$t/r"; git config user.name T; git config user.email t@x.y
c() { git commit -q --allow-empty "$@"; git rev-parse HEAD; }
n=0; ok() { n=$((n + 1)); if eval "$2"; then echo "ok $n $1"; else echo "NOT OK $n $1"; exit 1; fi; }
run() { env "$@" sh "$here/ahem.sh"; }
A=$(c -m 'fix: ignore CVE' -m 'Sec-Ack-Request: @alice')
B=$(c -m 'feat: two people' -m 'Notify: @bob, @carol
sec-ack-request: @alice')
C=$(c -m 'docs: thanks to @dave' -m 'Thanks @dave, see @types/node.' -m 'Co-authored-by: X <x@y.z>')
D=$(c -m 'feat: squashed (#1)' -m '* one' -m 'Notify: @erin' -m '* two' -m 'more text')
E=$(c -m 'ack: x' -m 'Sec-Ack-By: @alice')
F=$(c -m 'feat: ping @frank `now`' -m 'Notify: @bob')
G=$(GIT_AUTHOR_DATE=$(git log -1 --format=%aI "$A") git commit -q --allow-empty -m 'fix: ignore CVE' -m 'Sec-Ack-Request: @alice'; git rev-parse HEAD)
H=$(c -m 'feat: team' -m 'Notify: @org/team')
git init -q --bare "$t/o.git"; git remote add origin "$t/o.git"
out=$(run AHEM_DRY_RUN=true); ok 'dry run posts nothing' '[ -z "$(ls "$STORE")" ]'
out=$(run AHEM_DRY_RUN=false); ls "$STORE" > "$t/first"
ok 'asks alice for a thumbs up' 'grep -q "@alice, please react to this comment: 👍 acknowledged · 👎 declined" "$STORE/$A"'
ok 'informs and asks in one comment' 'grep -q "@bob, @carol, this is" "$STORE/$B" && grep -q "@alice, please" "$STORE/$B"'
ok 'ignores names in prose' '[ ! -e "$STORE/$C" ]'
ok 'finds trailers after a squash' 'grep -q "@erin" "$STORE/$D"'
ok 'an -Ack-By is no request' '[ ! -e "$STORE/$E" ]'
ok 'names in a title stay in code' 'grep -qF "Ahem. \`feat: ping @frank now\`" "$STORE/$F"'
ok 'skips a cherry-pick' '[ ! -e "$STORE/$G" ]'
ok 'leaves teams alone' '[ ! -e "$STORE/$H" ]'
cat "$STORE"/* | git hash-object --stdin > "$t/h1"; out=$(run AHEM_DRY_RUN=false); cat "$STORE"/* | git hash-object --stdin > "$t/h2"
ok 'a second run asks nobody again' 'cmp -s "$t/h1" "$t/h2" && echo "$out" | grep -q "asked: 0"'
st() { run AHEM_DRY_RUN=false AHEM_STATUS_FILE="$t/st" >/dev/null; }
sa=$(git rev-parse --short "$A"); sb=$(git rev-parse --short "$B"); TAB=$(printf '\t')
st; ok 'without a thumb the request is open' 'grep -q "^open${TAB}alice${TAB}$sa${TAB}fix" "$t/st"'
ok 'a plain mention is not tracked' '! grep -qE "bob|carol|erin" "$t/st"'
echo 'mallory +1' > "$STORE.thumbs/$A"; st; ok 'a stranger cannot acknowledge' 'grep -q "^open${TAB}alice${TAB}$sa" "$t/st"'
echo 'Alice +1' >> "$STORE.thumbs/$A"; echo 'bob +1' > "$STORE.thumbs/$B"; st
ok 'the named person can, any case' 'grep -q "^acknowledged${TAB}alice${TAB}$sa" "$t/st"'
ok 'a thumb on a plain mention changes nothing' '! grep -q bob "$t/st" && grep -q "^open${TAB}alice${TAB}$sb" "$t/st"'
git push -q origin --delete ahem-sayless; rec() { run AHEM_DRY_RUN=false AHEM_LIMIT=20 "$@"; }
lg() { git --git-dir="$t/o.git" log --format=%s "$@" ahem-sayless; }
run AHEM_DRY_RUN=true AHEM_LIMIT=20 >/dev/null; ok 'a dry run pushes no record' '[ -z "$(git ls-remote origin)" ]'
rec >/dev/null; first=$(lg | wc -l); ok 'the record starts with every state' 'lg | grep -qx "acknowledged: alice $sa" && lg | grep -qx "open: alice $sb" && ! lg | grep -qE "bob|carol|erin"'
rec >/dev/null; ok 'no change, no entry' '[ "$(lg | wc -l)" -eq "$first" ]'
mv "$STORE.thumbs/$A" "$t/keep"; rec >/dev/null; rec >/dev/null; ok 'a thumb taken back is one entry' '[ "$(lg -1)" = "open: alice $sa" ] && [ "$(lg | wc -l)" -eq $((first + 1)) ]'
ok 'and the earlier one stays on record' 'lg | grep -qx "acknowledged: alice $sa"'
mv "$t/keep" "$STORE.thumbs/$A"; rec >/dev/null; ok 'a new thumb is a new entry' '[ "$(lg -1)" = "acknowledged: alice $sa" ]'
ok 'the record holds no files' '[ -z "$(git --git-dir="$t/o.git" ls-tree ahem-sayless)" ]'
echo x > x; git add x; git commit -qm x; git push -q origin HEAD:refs/heads/main; m=$(git ls-remote origin main)
ok 'a branch with files is refused' '! rec AHEM_LOG_BRANCH=main >/dev/null 2>&1 && [ "$m" = "$(git ls-remote origin main)" ]'
rm "$STORE.thumbs/$A"; st; ok 'taking the thumb back reopens it' 'grep -q "^open${TAB}alice${TAB}$sa" "$t/st"'
rm -f "$STORE"/* "$STORE.thumbs"/*; run AHEM_DRY_RUN=false AHEM_ONLY="$D" >/dev/null; ok 'only= touches one commit' '[ "$(ls "$STORE")" = "$D" ]'
rm -f "$STORE"/*; run AHEM_DRY_RUN=false AHEM_ONLY="$A" FAKE_AUTHOR=Alice >/dev/null; ok 'the author is not asked' '[ -z "$(ls "$STORE")" ]'
run AHEM_DRY_RUN=false AHEM_ASK_REACTION='Cc: false' AHEM_ONLY="$D" >/dev/null; ok 'a key outside the map is left alone' '[ -z "$(ls "$STORE")" ]'
out=$(run AHEM_DRY_RUN=false AHEM_LIMIT=1); ok 'limit holds' '[ "$(ls "$STORE" | wc -l)" -eq 1 ] && echo "$out" | grep -q postponed'
rm -f "$STORE"/* "$STORE.thumbs"/*; J=$(c -m 'feat: own words' -m 'Heads-Up: @gina
Needs-Eyes: @hugo'); sj=$(git rev-parse --short "$J"); git push -q origin --delete ahem-sayless
own() { run AHEM_DRY_RUN=false AHEM_ONLY="$J" AHEM_STATUS_FILE="$t/st" AHEM_ASK_REACTION="$1" >/dev/null; }
own '# our own words
needs-eyes:   false   # trailing note'
ok 'own keywords work, any case' 'grep -q "@hugo, this is" "$STORE/$J" && ! grep -q gina "$STORE/$J"'
ok 'a map that asks nothing writes no branch' '[ -z "$(git ls-remote origin ahem-sayless)" ]'
rm "$STORE/$J"; own 'Needs-Eyes: true'; ok 'any keyword can be recorded' '[ "$(lg)" = "open: hugo $sj" ]'
ok 'a key listed twice fails' '! own "Notify: false
notify: true" 2>/dev/null'
ok 'anything but true or false fails' '! own "Notify: maybe" 2>/dev/null'
ok 'a key without a value fails' '! own "Notify" 2>/dev/null'
th="$STORE.thumbs/$J"; rx() { run AHEM_DRY_RUN=false AHEM_ONLY="$J" AHEM_STATUS_FILE="$t/st" AHEM_ASK_REACTION='Needs-Eyes: true' AHEM_REACTIONS="$1" >/dev/null; }
is() { grep -q "^$1${TAB}hugo${TAB}$sj" "$t/st"; }
own3='rocket: shipped
👀: looking
❤️: loved'
rm -f "$STORE/$J"; rx "$own3"; ok 'the comment lists the choices' 'grep -qF "🚀 shipped · 👀 looking · ❤️ loved" "$STORE/$J"'
echo 'hugo +1' > "$th"; rx "$own3"; ok 'a reaction without a meaning is ignored' 'is open'
echo 'hugo eyes' >> "$th"; rx "$own3"; ok 'own meanings work' 'is looking && [ "$(lg -1)" = "looking: hugo $sj" ]'
echo 'hugo rocket' >> "$th"; rx "$own3"; ok 'several reactions are all kept' 'is shipped,looking && [ "$(lg -1)" = "shipped,looking: hugo $sj" ]'
rm "$th"; rx "$own3"; ok 'none left means open again' 'is open && [ "$(lg -1)" = "open: hugo $sj" ]'
echo 'hugo -1' > "$th"; rx ''; ok 'by default a thumbs down declines' 'is declined'
rm -f "$STORE/$J"; all='👍: a
👎: b
😄: c
🎉: d
😕: e
❤️: f
🚀: g
👀: h'
for names in '+1 -1 laugh hooray confused heart rocket eyes' 'thumbsup thumbsdown smile tada confused heart rocket eyes'; do
  for x in $names; do echo "hugo $x"; done > "$th"; rx "$all"
  ok "all eight are read as ${names%% *} and so on" 'is a,b,c,d,e,f,g,h'
done
echo 'hugo thumbsup_tone3' > "$th"; rx ''; ok 'a skin tone makes no difference' 'is acknowledged'
echo 'hugo duck' > "$th"; rx ''; ok 'a reaction only GitLab has is ignored' 'is open'
rx 'thumbsup: fine'; ok 'both names work in the map' 'is open'
rm "$STORE/$J"; rx '🦆: quack
👀: looking'; ok 'an emoji not on both is skipped' '! grep -q quack "$STORE/$J" && grep -q "👀 looking" "$STORE/$J"'
cp "$STORE/$J" "$t/before"; echo 'hugo duck
hugo rocket
mallory eyes' > "$th"; rx '👀: looking'; ok 'other reactions never lead to a comment' 'cmp -s "$STORE/$J" "$t/before" && is open'
run AHEM_DRY_RUN=true AHEM_ONLY="$J" AHEM_ASK_REACTION='Needs-Eyes: true' AHEM_REACTIONS='👀: looking
🦆: quack' >/dev/null 2> "$t/log" || true
ok 'the log says what was skipped and why' 'grep -q "🦆 skipped" "$t/log" && grep -q "duck from hugo ignored: has no meaning" "$t/log" && grep -q "eyes from mallory ignored: wasn.t asked" "$t/log"'
ok 'a reserved meaning fails' '! rx "👍: open" 2>/dev/null'
ok 'a meaning of two words fails' '! rx "👍: got it" 2>/dev/null'
ok 'the same reaction twice fails' '! rx "👍: yes
+1: no" 2>/dev/null'
rm -f "$STORE"/*; mv "$t/bin/gh" "$t/gh"; printf '#!/bin/sh\ncase "$*" in *body=*) touch "%s/posted" ;; esac\nexit 1\n' "$t" > "$t/bin/gh"; chmod +x "$t/bin/gh"
ok 'if the comments are unreadable, nobody is asked' '! run AHEM_DRY_RUN=false AHEM_ONLY="$A" >/dev/null 2>&1 && [ ! -e "$t/posted" ]'; mv "$t/gh" "$t/bin/gh"
ok 'a typo in dry-run fails' '! run AHEM_DRY_RUN=yes >/dev/null 2>&1'
echo "all $n passed"
