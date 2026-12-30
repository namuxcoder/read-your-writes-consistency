#!/bin/bash
# Play the consistency video's story, stage by stage: a $100 deposit, then a refresh.
# Each stage draws a chart of the messages, then runs the real curl and psql commands and shows their output.
# Every answer is checked. A wrong answer stops the demo with exit 1 and says why.
#   ./demo.sh               wait for Enter before each stage. q quits
#   ./demo.sh --no-pause    run every stage without waiting
set -euo pipefail
cd "$(dirname "$0")"
export PORT=${PORT:-8080}  # to use another port: PORT=18080 ./demo.sh
API=http://localhost:$PORT
T=$(mktemp -d)
JAR=$T/jar      # the cookie jar, as a browser keeps it
OTHER=$T/other  # a second device

PAUSE=yes
case "${1:-}" in
  "") ;;
  --no-pause) PAUSE="" ;;
  *) echo "Usage: ./demo.sh [--no-pause]"; exit 2 ;;
esac
[ -t 0 ] && [ -t 1 ] || PAUSE=""  # no terminal, so nobody can press Enter

# Colors, the same in the chart and in the output: red is wrong or failed, yellow is behind, green is up to date
if [ -t 1 ]; then RED=$'\033[31m' YELLOW=$'\033[33m' GREEN=$'\033[32m' BOLD=$'\033[1m' DIM=$'\033[2m' OFF=$'\033[0m'
else RED="" YELLOW="" GREEN="" BOLD="" DIM="" OFF=""; fi
paint() { sed -E "s/(Can't confirm[^\"]*|HTTP 503|DOWN)/$RED\\1$OFF/g; s/(PAUSED|paused|behind)/$YELLOW\\1$OFF/g"; }

# ---- The chart: one vertical line for each part, one arrow for each message, in time order ----

NAMES=() COLS=() WIDTH=0 CHART=""
chart() { # chart <part>...: start a chart with these parts, from left to right
  local i=0 line
  NAMES=("$@") COLS=()
  for _ in "$@"; do COLS+=($((6 + i * 16))); i=$((i + 1)); done
  WIDTH=$((${COLS[$((i - 1))]} + 1))
  line=$(printf "%$((WIDTH + 30))s" "")
  for i in "${!NAMES[@]}"; do line=$(put "$line" $((${COLS[$i]} - ${#NAMES[$i]} / 2)) "${NAMES[$i]}"); done
  CHART="${BOLD}${line%"${line##*[! ]}"}${OFF}"$'\n'
  add "$(lifelines)"
}
col() { local i; for i in "${!NAMES[@]}"; do [ "${NAMES[$i]}" != "$1" ] || { echo "${COLS[$i]}"; return; }; done; }
put() { echo "${1:0:$2}$3${1:$(($2 + ${#3}))}"; }  # put <line> <column> <text>: write the text over the line
lifelines() { local line i; line=$(printf "%$((WIDTH + 30))s" ""); for i in "${COLS[@]}"; do line=$(put "$line" "$i" "|"); done; echo "$line"; }
add() { CHART+="${1%"${1##*[! ]}"}"$'\n'; }  # add one line to the chart
color() { case "${1:-}" in bad) echo "$RED" ;; wait) echo "$YELLOW" ;; good) echo "$GREEN" ;; esac; }
label() { # label <line> <column> <text> [bad|wait|good]: write a label, in color
  local line c; line=$(put "$1" "$2" "$3"); c=$(color "${4:-}")
  [ -z "$c" ] || line="${line:0:$2}$c$3$OFF${line:$(($2 + ${#3}))}"
  echo "$line"
}
msg() { # msg <from> <to> <label> [bad|wait|good]: one message, drawn as an arrow
  local x y lo hi line i
  x=$(col "$1"); y=$(col "$2"); lo=$((x < y ? x : y)); hi=$((x < y ? y : x))
  add "$(label "$(lifelines)" $((lo + 2)) "$3" "${4:-}")"
  line=$(lifelines); for ((i = lo + 1; i < hi; i++)); do line=$(put "$line" $i "-"); done
  if [ "$y" -gt "$x" ]; then line=$(put "$line" $((hi - 1)) ">"); else line=$(put "$line" $((lo + 1)) "<"); fi
  add "$line"
}
event() { local x; x=$(col "$1"); add "$(label "$(lifelines)" $((x - ${#2} / 2)) "$2" "${3:-}")"; }  # event <part> <text> [color]
draw() { add "$(lifelines)"; printf '\n%s' "$CHART" | paint; }

# ---- The stage: a title, the chart, the steps with their real commands and output, then the checks ----

OKS=""
ok() { OKS+="   ${GREEN}OK${OFF}  $1"$'\n'; }
oks() { [ -z "$OKS" ] || printf '\n%s' "$OKS"; OKS=""; }
fail() { oks; echo "   ${RED}FAILED${OFF}  $*"; exit 1; }
set -E; trap 'echo "   ${RED}STOPPED${OFF} at line $LINENO: $BASH_COMMAND"' ERR  # never stop without a reason

STAGES=0
pause() { # Enter: the next stage. q: quit
  local key
  [ -n "$PAUSE" ] || return 0
  printf '\n   [Enter] next stage   [q] quit '
  read -r key || { PAUSE=""; return 0; }  # the terminal is gone: don't wait for it
  case "$key" in q|Q) echo "   You stopped the demo. To remove the containers: docker compose down -v"; exit 0 ;; esac
}
stage() { [ "$STAGES" = 0 ] || pause; STAGES=$((STAGES + 1)); printf '\n%s=== %s%s\n' "$BOLD" "$*" "$OFF"; }
step() { printf '\n   %s%s%s\n' "$BOLD" "$*" "$OFF"; }
shown() { echo "   ${DIM}\$${OFF} $*"; }  # print a command as you would type it
note() { echo "   ${DIM}($*)${OFF}"; }

# ---- The commands ----

sql() { docker compose exec -T "$1" psql -U postgres -tAc "$2"; }

start() { # build and start everything. If that fails, say why
  note "starting the containers. The first time can take a few minutes"
  if ! docker compose up -d --build --wait >"$T/log" 2>&1; then
    tail -5 "$T/log" | sed 's/^/   /'
    grep -qE 'port is already allocated|address already in use' "$T/log" &&
      echo "   Another program uses port $PORT. Stop it, or pick another port: PORT=18080 $0"
    fail "the containers did not start"
  fi
  # After a port clash, Docker can start the app without its port. Then another program would answer us.
  docker compose port app 8080 >/dev/null 2>&1 ||
    fail "another program uses port $PORT. Stop it, or pick another port: PORT=18080 $0"
  for _ in $(seq 60); do curl -sf -X GET "$API/status" >/dev/null && return; sleep 0.5; done
  docker compose logs --tail 5 app; fail "the app does not answer on $API"
}

KNOWN=0  # the newest balance this browser has seen. A lower balance is a wrong answer, so it is red
TRUTH=0  # the balance on the primary, with every deposit
call() { # call <method> <path> [jar|other|none]: show the curl command, run it, show its answer. Sets CODE and BODY
  local who=${3:-jar} text="curl -X $1" opts=() out
  case "$who" in jar) text+=" -b jar -c jar"; opts=(-b "$JAR" -c "$JAR") ;; other) text+=" -c other"; opts=(-c "$OTHER") ;; esac
  case "$2" in *'?'*) text+=" 'localhost:$PORT$2'" ;; *) text+=" localhost:$PORT$2" ;; esac
  shown "$text | jq -c 'del(.replay_lsn)'"
  out=$(curl -sS ${opts[@]+"${opts[@]}"} -X "$1" -w '\n%{http_code}' "$API$2" || true)
  CODE=${out##*$'\n'}; BODY=${out%$'\n'*}
  if [ "$1 $CODE" = "POST 200" ]; then TRUTH=$(jq .balance <<<"$BODY"); [ "$who" = other ] || KNOWN=$TRUTH; fi
  answer
  if [ "$1 $CODE $who" = "GET 200 jar" ]; then local n; n=$(jq .balance <<<"$BODY"); [ "$n" -le "$KNOWN" ] || KNOWN=$n; fi
}
answer() { # print the body without the replica positions, with the balance in color
  local text n c; text=$(jq -c 'del(.replay_lsn)' <<<"$BODY" 2>/dev/null || echo "$BODY")
  n=$(jq -r '.balance // empty' <<<"$BODY" 2>/dev/null || true)
  if [ -n "$n" ]; then
    if [ "$n" -lt "$KNOWN" ]; then c=$RED; else c=$GREEN; fi
    text=${text/\"balance\":$n/\"balance\":$c$n$OFF}
  fi
  echo "   $text ${DIM}HTTP $CODE${OFF}" | paint
}

expect() { # expect <http code> <jq test on BODY> <what it proves>
  [ "$CODE" = "$1" ] || fail "$3: expected HTTP $1, got HTTP $CODE $BODY"
  jq -e "$2" >/dev/null <<<"$BODY" || fail "$3: expected $2, got $BODY"
  ok "$3"
}

up() { [ -n "$(docker compose ps -q --status running "$1")" ]; }
servers() { # what each server holds now: its balance, its position, and whether it applies changes
  local s bal pos applying c
  echo; shown "docker compose exec <server> psql -U postgres -c \"SELECT balance, <position> FROM accounts WHERE user_id = 'ana'\""
  note "run once on each server. <position> is pg_current_wal_lsn() on the primary, pg_last_wal_replay_lsn() on a replica"
  printf '    %-9s | %7s | %-10s | %s\n' server balance position "applying changes"
  echo "   -----------+---------+------------+------------------"
  for s in primary replica-a replica-b; do
    if ! up "$s"; then printf '    %-9s | %7s | %-10s | %s\n' "$s" "" "" "DOWN" | paint; continue; fi
    if [ "$s" = primary ]; then
      IFS='|' read -r bal pos <<<"$(sql "$s" "SELECT balance, pg_current_wal_lsn() FROM accounts WHERE user_id = 'ana'")"
      applying="it is the primary"
    else
      IFS='|' read -r bal pos <<<"$(sql "$s" "SELECT balance, pg_last_wal_replay_lsn() FROM accounts WHERE user_id = 'ana'")"
      if [ "$(sql "$s" "SELECT pg_is_wal_replay_paused()")" = t ]; then applying=paused; else applying=yes; fi
    fi
    if [ "$bal" -lt "$TRUTH" ]; then c=$RED; else c=$GREEN; fi
    printf '    %-9s | %s%7s%s | %-10s | %s\n' "$s" "$c" "$bal" "$OFF" "$pos" "$applying" | paint
  done
}

pause_replay() { # pause_replay <replica> pause|resume
  shown "docker compose exec $1 psql -U postgres -c \"SELECT pg_wal_replay_$2()\""
  sql "$1" "SELECT pg_wal_replay_$2()" >/dev/null
}

position() { awk '$6 == "position" {print $7}' "$JAR"; }  # what the app remembers for this browser

caught_up() { # caught_up <replica>: wait until it has replayed everything on the primary
  local p; p=$(sql primary "SELECT pg_current_wal_lsn()")
  for _ in $(seq 50); do
    [ "$(sql "$1" "SELECT pg_last_wal_replay_lsn() >= '$p'")" = t ] && { sleep 0.3; return; }  # 0.3 s: 6 app polls
    sleep 0.2
  done
  fail "$1 did not catch up to $p"
}

FAILOVER=""  # set during the failover stage, which breaks the copies on purpose
restore() { # on any exit: primary up, both replicas replaying, no cookie jar
  if [ -n "$FAILOVER" ]; then  # replica B is a primary now, so the copies can't be repaired. Start again next time
    docker compose down -v >/dev/null 2>&1 || true; rm -rf "$T"; return
  fi
  docker compose start primary >/dev/null 2>&1 || true
  for r in replica-a replica-b; do sql "$r" "SELECT pg_wal_replay_resume()" >/dev/null 2>&1 || true; done
  rm -rf "$T"
}
trap restore EXIT

# ---- The story ----

stage "Stage 1. The setup: one app, one primary, two replicas. The balance is \$0"
start
sql primary "UPDATE accounts SET balance = 0 WHERE user_id = 'ana'" >/dev/null
caught_up replica-a; caught_up replica-b
chart Browser App Primary "Replica A" "Replica B"
msg Browser App "deposit"
msg App Primary "write"
msg Primary "Replica A" "changes"
msg Primary "Replica B" "changes"
msg Browser App "balance?"
msg App "Replica B" "read"
draw
note "writes go to the primary. The primary sends its changes to both replicas. Reads go to a replica"
step "1. Every server has \$0, at the same position"
servers
echo; call GET /status none
expect 200 '.replay_lsn["replica-a"] == .replay_lsn["replica-b"]' "both replicas are at the same position"
oks

stage "Stage 2. The problem: replica A falls behind, a user deposits \$100, and the refresh says \$0"
chart Browser App Primary "Replica A" "Replica B"
event "Replica A" "[PAUSED]" wait
msg Browser App "deposit \$100"
msg App Primary "add \$100"
msg Primary App "\$100, at position P1"
msg App Browser "\$100, cookie P1" good
msg Primary "Replica B" "changes to P1"
msg Browser App "balance? (naive)"
msg App "Replica A" "read balance"
msg "Replica A" App "\$0" bad
msg App Browser "\$0" bad
draw
step "1. Stop replica A from applying changes"
pause_replay replica-a pause
[ "$(sql replica-a "SELECT pg_is_wal_replay_paused()")" = t ] || fail "replica-a is not paused"
ok "replica A is paused"
step "2. Deposit \$100. The app keeps the position in a cookie"
call POST /deposit
expect 200 '.balance == 100' "the deposit returned \$100"
DEPOSIT=$(position); [ -n "$DEPOSIT" ] || fail "no position cookie in the jar"
caught_up replica-b
servers
step "3. Refresh, with no read-your-writes rule"
call GET '/balance?routing=naive'
expect 200 '.balance == 0 and .served_by == "replica-a"' "the refresh went to replica A, and showed \$0"
oks

stage "Stage 3. The question: how do you guarantee users see their own deposits? Nothing to run"

stage "Stage 4. The fix: the app remembers position $DEPOSIT, skips replica A, and reads replica B"
chart Browser App Primary "Replica A" "Replica B"
msg Browser App "balance? cookie P1"
event App "[A is behind P1: skip]" wait
msg App "Replica B" "read balance"
msg "Replica B" App "\$100" good
msg App Browser "\$100" good
draw
step "1. The cookie carries the position"
shown "grep position jar"
grep position "$JAR" | sed 's/^/   /'
step "2. Refresh"
call GET /balance
expect 200 '.balance == 100 and .served_by == "replica-b"' "the app skipped replica A, and replica B answered \$100"
oks

stage "Stage 4, continued. Replica B falls behind too, so the primary answers"
chart Browser App Primary "Replica A" "Replica B"
event "Replica B" "[PAUSED]" wait
msg Browser App "deposit \$100"
msg App Primary "add \$100"
msg Primary App "\$200, at position P2"
msg App Browser "\$200, cookie P2" good
msg Browser App "balance? cookie P2"
event App "[A, B behind P2]" wait
msg App Primary "read balance"
msg Primary App "\$200" good
msg App Browser "\$200" good
draw
step "1. Stop replica B too, then deposit \$100"
pause_replay replica-b pause
call POST /deposit
expect 200 '.balance == 200' "the deposit returned \$200"
servers
step "2. Refresh"
call GET /balance
expect 200 '.balance == 200 and .served_by == "primary"' "no replica has P2, so the primary answered \$200"
oks

stage "Stage 4, remember each read. Another device deposits \$100. Your balance must not go up and then down"
chart Browser App Primary "Replica A" "Replica B"
event Primary "[other device: +\$100]"
msg Primary "Replica B" "changes"
msg Browser App "balance?"
msg App "Replica A" "read balance"
msg "Replica A" App "\$200" good
msg App Browser "\$200, cookie moves"
msg Browser App "balance?"
msg App "Replica B" "read balance"
msg "Replica B" App "\$300" good
msg App Browser "\$300, cookie moves"
msg Browser App "balance?"
event App "[A is behind the cookie]" wait
msg App "Replica B" "read balance"
msg "Replica B" App "\$300" good
msg App Browser "\$300, never \$200 again" good
draw
step "1. Both replicas catch up. Then replica A stops again"
pause_replay replica-a resume
pause_replay replica-b resume
caught_up replica-a; caught_up replica-b
pause_replay replica-a pause
step "2. Another device deposits \$100. It has its own cookie jar"
call POST /deposit other
expect 200 '.balance == 300' "the other device's deposit returned \$300"
caught_up replica-b
servers
step "3. Refresh six times"
LAST=0
for _ in 1 2 3 4 5 6; do
  call GET /balance; NOW=$(jq .balance <<<"$BODY")
  [ "$NOW" -ge "$LAST" ] || fail "the balance went from $LAST back to $NOW"
  LAST=$NOW
done
[ "$LAST" = 300 ] || fail "expected 300 at the end, got $LAST"
ok "the balance never went down, and ended at \$300"
oks

stage "Stage 5. The harder part: when servers can't reach each other, choose consistency or availability. Nothing to run"

stage "Stage 6. Choosing consistency: no replica has caught up and the primary is down, so return an error"
chart Browser App Primary "Replica A" "Replica B"
event "Replica B" "[PAUSED]" wait
msg Browser App "deposit \$100"
msg App Primary "add \$100"
msg Primary App "\$400, at position P4"
msg App Browser "\$400, cookie P4" good
event Primary "[DOWN]"
msg Browser App "balance? cookie P4"
event App "[no server has P4]" bad
msg App Browser "503 can't confirm" bad
draw
step "1. Stop replica B, deposit \$100, then stop the primary"
pause_replay replica-b pause
call POST /deposit
expect 200 '.balance == 400' "the deposit returned \$400"
shown "docker compose stop primary"
docker compose stop primary >/dev/null 2>&1
servers
step "2. Refresh"
call GET /balance
expect 503 '.error == "Can'"'"'t confirm your latest balance. Try again."' "the app returned an error, not an old balance"
oks

stage "Stage 6, continued. The primary is still down, but replica B catches up, so it may answer"
chart Browser App Primary "Replica A" "Replica B"
event Primary "[DOWN]"
event "Replica B" "[applies its saved changes: P4]" good
msg Browser App "balance? cookie P4"
msg App "Replica B" "read balance"
msg "Replica B" App "\$400" good
msg App Browser "\$400" good
draw
step "1. Replica B applies the changes it already received"
pause_replay replica-b resume
sleep 1
servers
step "2. Refresh"
call GET /balance
expect 200 '.balance == 400 and .served_by == "replica-b"' "replica B has P4, so it answered \$400"
oks

stage "Stage 6, the limit. A user who never deposited can still get an old balance from replica A"
KNOWN=400  # the true balance. A user with no cookie can't know it, but you can
chart Browser App Primary "Replica A" "Replica B"
msg Browser App "balance? no cookie"
msg App "Replica A" "read balance"
msg "Replica A" App "\$200" bad
msg App Browser "\$200" bad
msg Browser App "balance? no cookie"
msg App "Replica B" "read balance"
msg "Replica B" App "\$400" good
msg App Browser "\$400" good
draw
step "1. Two reads with no cookie. The app takes turns, so they reach both replicas"
SEEN=""
for _ in 1 2; do call GET /balance none; SEEN="$SEEN $(jq .balance <<<"$BODY")"; done
[[ $SEEN == *" 200"* && $SEEN == *" 400"* ]] || fail "expected one read of 200 and one of 400, got$SEEN"
ok "one old answer, one new answer: the rule only protects your own writes"
oks

stage "Beyond the video: the primary dies, and a replica takes over. Is your position still good?"
chart Browser App Primary "Replica A" "Replica B"
event "Replica B" "[CUT OFF]" bad
msg Browser App "deposit \$100"
msg App Primary "add \$100"
msg Primary App "\$500, at position P5"
msg App Browser "\$500, cookie P5" good
msg Primary "Replica A" "changes to P5"
event Primary "[DIES]" bad
event "Replica B" "[PROMOTED]" wait
event "Replica B" "[past P5: check says yes]" wait
event "Replica B" "[balance \$400: deposit lost]" bad
draw
note "this stage breaks the copies on purpose. At the end the demo deletes the containers, and the next run builds them again"
FAILOVER=yes
step "1. Bring every server back, with both replicas up to date"
shown "docker compose start primary"
docker compose start primary >/dev/null 2>&1
for _ in $(seq 60); do curl -sf -X GET "$API/status" >/dev/null && break; sleep 0.5; done
pause_replay replica-a resume
pause_replay replica-b resume
caught_up replica-a; caught_up replica-b
step "2. Cut replica B off from the primary. Then deposit \$100"
B=$(docker compose ps -q replica-b)
NET=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$B")
shown "docker network disconnect $NET $(docker inspect -f '{{.Name}}' "$B" | tr -d /)"
docker network disconnect "$NET" "$B"
call POST /deposit
expect 200 '.balance == 500' "the deposit returned \$500"
P5=$(position)
caught_up replica-a
servers
step "3. The primary dies. Replica B is promoted to be the new primary, and takes new writes"
shown "docker compose kill primary"
docker compose kill primary >/dev/null 2>&1
shown "docker compose exec replica-b psql -U postgres -c \"SELECT pg_promote()\""
[ "$(sql replica-b "SELECT pg_promote()")" = t ] || fail "replica-b was not promoted"
ok "replica B is the new primary"
shown "docker compose exec replica-b psql -U postgres -c \"CREATE TABLE other_work AS SELECT generate_series(1, 1000)\""
sql replica-b "CREATE TABLE other_work AS SELECT generate_series(1, 1000)" >/dev/null  # new writes move its position on
step "4. Compare replica B's position with the cookie, as the app does"
Q="SELECT pg_current_wal_lsn() AS position, pg_current_wal_lsn() >= '$P5' AS past_the_cookie, balance, ('x' || left(pg_walfile_name(pg_current_wal_lsn()), 8))::bit(32)::int AS timeline FROM accounts WHERE user_id = 'ana'"
shown "docker compose exec replica-b psql -U postgres -c \"$Q\""
docker compose exec -T replica-b psql -U postgres -c "$Q" | sed '/^$/d; s/^/   /' | sed -E "s/\| t /| $YELLOW""t$OFF /; s/\|( +)400 \|/|\\1$RED""400$OFF |/"
IFS='|' read -r _ PAST BALANCE TIMELINE <<<"$(sql replica-b "$Q")"
[ "$PAST" = t ] || fail "expected replica B's position to be past $P5"
ok "replica B is past the cookie's position $P5, so the check says yes"
[ "$BALANCE" = 400 ] || fail "expected replica B to have the old balance of 400, got $BALANCE"
ok "but replica B has \$400: the \$100 deposit is gone"
[ "$TIMELINE" = 2 ] || fail "expected replica B to be on timeline 2, got $TIMELINE"
ok "the deposit was written on timeline 1. Replica B is on timeline 2, so the positions don't compare"
step "5. Delete the broken copies"
shown "docker compose down -v"
docker compose down -v >/dev/null 2>&1
FAILOVER=""; rm -rf "$T"; trap - EXIT
oks

printf '\n%sEvery stage gave the expected answer.%s\n' "$GREEN" "$OFF"
