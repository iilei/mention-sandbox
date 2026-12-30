#!/bin/sh
# The same behaviour on GitLab, against test/fake_gitlab.py with the real curl, jq and git push.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd); t=$(mktemp -d)
echo '{}' > "$t/db"; mkdir -p "$t/srv/g"; git init -q --bare -b main "$t/srv/g/p.git"
git --git-dir="$t/srv/g/p.git" config http.receivepack true; git --git-dir="$t/srv/g/p.git" config receive.advertisePushOptions true
printf '#!/bin/sh\necho "$GIT_PUSH_OPTION_0" > "%s/option"\n' "$t" > "$t/srv/g/p.git/hooks/pre-receive"; chmod +x "$t/srv/g/p.git/hooks/pre-receive"
python3 "$here/test/fake_gitlab.py" "$t/srv" "$t/db" > "$t/port" & pid=$!
trap 'kill $pid 2>/dev/null; rm -rf "$t"' EXIT
i=0; while [ ! -s "$t/port" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
url=http://127.0.0.1:$(cat "$t/port")
export GITLAB_CI=true CI_SERVER_URL="$url" CI_SERVER_HOST=127.0.0.1 CI_API_V4_URL="$url/api/v4" CI_API_GRAPHQL_URL="$url/api/graphql" CI_PROJECT_ID=7 CI_PROJECT_PATH=g/p AHEM_TOKEN=glpat-test no_proxy=127.0.0.1 NO_PROXY=127.0.0.1
unset GITHUB_REPOSITORY GITHUB_STEP_SUMMARY 2>/dev/null || true
git init -q -b main "$t/r"; cd "$t/r"; git config user.name T; git config user.email t@x.y; git remote add origin /nowhere
c() { git commit -q --allow-empty "$@"; git rev-parse HEAD; }
n=0; ok() { n=$((n + 1)); if eval "$2"; then echo "ok $n gitlab: $1"; else echo "NOT OK $n gitlab: $1"; cat "$t/log"; exit 1; fi; }
run() { env AHEM_DRY_RUN=false AHEM_STATUS_FILE="$t/st" "$@" sh "$here/ahem.sh" > "$t/log" 2>&1; }
db() { python3 - "$t/db" "$@" <<'P'
import json,sys
p,what,sha,*a=sys.argv[1:]; d=json.load(open(p)); c=d.setdefault(sha,{"notes":[]})
if what=="react": [n for n in c["notes"] if n["author"]["username"]=="project_1_bot"][-1]["awardEmoji"]["nodes"]=[{"name":x.split(":")[1],"user":{"username":x.split(":")[0]}} for x in a]
if what=="author": c["author"]=a[0]
if what=="other": c["notes"].append({"id":"gid://gitlab/Note/0","body":"<!-- ahem-sayless:v1 -->","url":"","system":False,"author":{"username":a[0]},"awardEmoji":{"nodes":[]}})
if what=="broken": d["broken"]=a[0]=="on"
if what=="count": print(sum(n["author"]["username"]=="project_1_bot" for n in c["notes"])); sys.exit()
if what=="text": print("\n".join(n["body"] for n in c["notes"])); sys.exit()
json.dump(d,open(p,"w"))
P
}
lg() { git --git-dir="$t/srv/g/p.git" log --format=%s "$@" ahem-sayless; }
A=$(c -m 'fix: ignore CVE' -m 'Sec-Ack-Request: @al.ice_1'); sa=$(git rev-parse --short "$A")
B=$(c -m 'feat: tell bob' -m 'Notify: @bob'); C=$(c -m 'feat: own' -m 'Notify: @carol'); T=$(printf '\t')
db author "$C" carol; db other "$A" mallory; db other "$A" eve
run AHEM_DRY_RUN=true; ok 'a dry run posts and pushes nothing' '[ "$(db count "$A")" = 0 ] && [ -z "$(git --git-dir="$t/srv/g/p.git" branch)" ]'
run; ok 'asks, also names with dots and underscores' 'db text "$A" | grep -q "@al.ice_1, please react to this comment: 👍 acknowledged"'
ok 'someone else pasting the marker changes nothing' '[ "$(db count "$A")" = 1 ]'
ok 'tells bob, but not the author' 'db text "$B" | grep -q "@bob, this is" && [ "$(db count "$C")" = 0 ]'
ok 'the record is pushed with the token' '[ "$(lg)" = "open: al.ice_1 $sa" ]'; ok 'without starting a pipeline' '[ "$(cat "$t/option")" = ci.skip ]'
run; ok 'a second run asks nobody again' '[ "$(db count "$A")" = 1 ] && [ "$(db count "$B")" = 1 ] && [ "$(lg | wc -l)" -eq 1 ]'
db react "$A" al.ice_1:thumbsup_tone2 al.ice_1:duck bob:thumbsup; run; ok 'reads the thumb, skin tone and all' 'grep -q "^acknowledged${T}al.ice_1${T}$sa" "$t/st" && [ "$(lg -1)" = "acknowledged: al.ice_1 $sa" ]'
ok 'the log says what was ignored' 'grep -q "duck from al.ice_1 ignored: has no meaning" "$t/log" && grep -q "thumbsup from bob ignored: wasn.t asked" "$t/log"'
db react "$A"; run; ok 'none left means open again' '[ "$(lg -1)" = "open: al.ice_1 $sa" ] && [ "$(lg | wc -l)" -eq 3 ]'
D=$(c -m 'fix: later' -m 'Sec-Ack-Request: @dan'); db broken x on; ok 'if GitLab gives no answer, nobody is asked' '! run && db broken x off && [ "$(db count "$D")" = 0 ]'
git --git-dir="$t/srv/g/p.git" config uploadpack.allowFilter true
echo big > big; git add big; OLD=$(GIT_COMMITTER_DATE="$(date -d '100 days ago' +%s) +0000" c -m 'old' -m 'Notify: @old'); X=$(c -m 'fix: new' -m 'Sec-Ack-Request: @fay'); echo big2 > big; git add big; Y=$(c -m 'top')
git push -q "$t/srv/g/p.git" HEAD:main 2>/dev/null; hdr="Authorization: Basic $(printf oauth2:glpat-test | base64)"
cl() { cd "$t"; rm -rf "$t/s"; git -c http.extraHeader="$hdr" clone -q --depth 1 "$url/g/p.git" "$t/s" 2>/dev/null; cd "$t/s"; git remote set-url origin /nowhere; }
cl; run AHEM_AUTOHEAL_SHALLOW=never; ok 'never leaves a shallow checkout alone' '[ "$(git rev-list --count HEAD)" -eq 1 ] && [ "$(db count "$X")" = 0 ]'
run; ok 'a shallow checkout is healed as far as the window' '[ "$(db count "$X")" = 1 ] && ! git cat-file -e "$OLD" 2>/dev/null'
ok 'without fetching any files' '! GIT_NO_LAZY_FETCH=1 git cat-file -e "$X^{tree}" 2>/dev/null'
run; ok 'and again without asking twice' '[ "$(db count "$X")" = 1 ]'
cl; run AHEM_AUTOHEAL_SHALLOW=full; ok 'full fetches every commit' 'git cat-file -e "$OLD" && [ "$(git rev-parse --is-shallow-repository)" = false ]'
cd "$t/r"; ok 'a wrong token fails' '! run AHEM_TOKEN=nope && grep -q "accept the token" "$t/log"'; ok 'a missing token fails' '! run AHEM_TOKEN= && grep -q "project access token" "$t/log"'
run; ok 'the token never appears in the log' '! grep -q glpat "$t/log"'
echo "all $n passed on gitlab"
