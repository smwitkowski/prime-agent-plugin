#!/usr/bin/env bash
# Self-check for `wait`, `status --brief`, `inbox --now` and `stop` worktree cleanup against a stub prime-agent. Needs jq and git.
set -euo pipefail
W="$(cd "$(dirname "$0")/.." && pwd)/bin/prime-worker"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export PRIME_WORKERS_DIR=$T/reg HOME=$T/home PATH="$T/bin:$PATH"
mkdir -p "$PRIME_WORKERS_DIR" "$HOME/.prime/agent/sessions" "$T/bin"
# stub: every session is idle; `send` records its message
cat > "$T/bin/prime-agent" <<'STUB'
#!/usr/bin/env bash
case $1 in
  -p) echo "$*" >> "$HOME/launch"; echo '{"id":"sid"}';;
  list) echo "{\"sessions\":[{\"sessionId\":\"sid\",\"activity\":\"$(cat "$HOME/activity" 2>/dev/null || echo idle)\",\"lifecycle\":\"active\"}]}";;
  send) printf '%s' "$4" > "$HOME/sent"; echo '{"deliveryStatus":"delivered"}';;
  schedule)
    if [ "$2" = list ]; then echo '{"jobs":[{"id":"j1","sessionId":"sid"},{"id":"j2","sessionId":"other"}]}';
    elif [ "$2" = cancel ]; then echo "$3" >> "$HOME/cancelled"; fi ;;
esac
STUB
chmod +x "$T/bin/prime-agent"
printf '#!/usr/bin/env bash\n[ "$1 $2" = "pr list" ] && cat "$HOME/gh-merged" 2>/dev/null; exit 0\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
fail() { echo "FAIL: $*"; echo "$out"; exit 1; }
S=$T/status; mkdir -p "$S"; printf 'sid\t%s\t%s\n' "$T" "$S" > "$PRIME_WORKERS_DIR/w"
reply='done\n## Result\nshipped it\n## Evidence\nlong log\n## Files changed\na.ts\n## Open questions\nnone'
printf '%s\n' "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"model\":\"m\",\"stopReason\":\"stop\",\"content\":[{\"type\":\"text\",\"text\":\"$reply\"}],\"usage\":{\"cost\":{\"total\":12.4},\"input\":1000,\"cacheRead\":0}}}" > "$HOME/.prime/agent/sessions/sid.jsonl"

out=$("$W" wait w 60)
[ "$(tail -1 <<<"$out")" = "WAIT: OK" ] || fail "last line not WAIT: OK"
grep -q '^shipped it$' <<<"$out" && grep -q '^## Open questions$' <<<"$out" || fail "Result/Open questions missing"
grep -q 'long log' <<<"$out" && fail "Evidence printed"
grep -q 'long log' "$S/last-reply.md" || fail "last-reply.md incomplete"

printf '%s\n' '{"type":"message","message":{"role":"assistant","stopReason":"stop","content":[]}}' >> "$HOME/.prime/agent/sessions/sid.jsonl"
out=$("$W" wait w 60) && fail "empty reply exited 0"
grep -q '^WAIT: FAILED empty reply' <<<"$(tail -1 <<<"$out")" || fail "last line not WAIT: FAILED"
# 2026-11-09: a question with no reply text comes back as the question, not as an empty reply
echo '{"needsInput":"which region?"}' > "$S/heartbeat.json"
out=$("$W" wait w 60) || fail "empty reply with a question exited nonzero"
[ "$(tail -1 <<<"$out")" = "WAIT: NEEDS INPUT: which region?" ] || fail "question masked by the empty reply"
rm "$S/heartbeat.json"

echo '{"phase":"build","needsInput":"which db?"}' > "$S/heartbeat.json"
out=$("$W" status --brief)
grep -q '^w  *idle  *hb 0m  *build .*NEEDS INPUT' <<<"$out" && grep -q 'live workers: 1' <<<"$out" || fail "status --brief"

out=$("$W" inbox --now w "use postgres" 2>/dev/null)
grep -q '^use postgres' "$HOME/sent" && grep -q '## Result' "$HOME/sent" || fail "idle inbox --now did not send the entry as a task"

# stop: a --worktree worktree is kept while unpushed, removed once merged
R=$T/repo; git init -q "$R"; git -C "$R" commit -q --allow-empty -m init
git -C "$R" worktree add -q -b prime/w2 "$R.prime-w2"
reg() { printf 'sid\t%s\t%s\t1\n' "$R.prime-w2" "$S" > "$PRIME_WORKERS_DIR/w2"; }
reg; git -C "$R.prime-w2" commit -q --allow-empty -m work
out=$("$W" stop w2); grep -q 'kept worktree.*neither pushed nor merged' <<<"$out" && [ -d "$R.prime-w2" ] || fail "unpushed worktree removed"
reg; touch "$R.prime-w2/x"; git -C "$R" merge -q prime/w2
out=$("$W" stop w2); grep -q 'kept worktree.*uncommitted' <<<"$out" || fail "dirty worktree not kept"
reg; rm "$R.prime-w2/x"
out=$("$W" stop w2); grep -q 'removed worktree' <<<"$out" && [ ! -d "$R.prime-w2" ] || fail "merged clean worktree not removed"
git -C "$R" show-ref -q --verify refs/heads/prime/w2 || fail "branch deleted"
# 2026-11-09: a squash-merged PR counts as merged once its head is the worktree's HEAD
git -C "$R" worktree add -q -b prime/w7 "$R.prime-w7"; git -C "$R.prime-w7" commit -q --allow-empty -m squashed
printf 'sid\t%s\t%s\t1\n' "$R.prime-w7" "$S" > "$PRIME_WORKERS_DIR/w7"; git -C "$R.prime-w7" rev-parse HEAD > "$HOME/gh-merged"
out=$("$W" stop w7); grep -q 'removed worktree' <<<"$out" && [ ! -d "$R.prime-w7" ] || fail "squash-merged worktree kept"
rm "$HOME/gh-merged"

out=$("$W" start --worktree w3 "$R" "task" 2>&1)
[ "$(git -C "$R.prime-w3" branch --show-current)" = prime/w3 ] || fail "start --worktree made no worktree"
[ "$(cut -f4 "$PRIME_WORKERS_DIR/w3")" = 1 ] && grep -qF "repo.prime-w3')" "$HOME/sent" || fail "worker not pointed at its worktree"

# 2026-10-28 guards
out=$("$W" start w4 "$R" "   " 2>&1) && fail "empty task accepted"; grep -q 'empty task' <<<"$out" || fail "empty task message"
out=$("$W" send w "" 2>&1) && fail "empty send accepted"
printf 'from a file\n' > "$T/msg"; "$W" send w --file "$T/msg" >/dev/null 2>&1; grep -q '^from a file' "$HOME/sent" || fail "send --file"
out=$("$W" start --budget=120 w5 "$T" "task" 2>&1); grep -q 'Budget: about \$120' "$HOME/sent" || fail "budget not in brief"
grep -q 'Never message another top-level worker' "$HOME/sent" && grep -q 'Your own subagents' "$HOME/sent" || fail "protocol lacks the no-sibling-messages rule"
out=$("$W" wait w 60 "make test >/dev/null") && fail "/dev/null gate accepted"; grep -q '^WAIT: FAILED gate sends output to /dev/null' <<<"$out" || fail "/dev/null gate message"
out=$("$W" wait w 60 "npm test | tail -3") && fail "piped gate accepted"
# early turn end: a reply without ## Result is nudged, not returned as done
printf '%s\n' '{"type":"message","message":{"role":"assistant","model":"m","stopReason":"stop","content":[{"type":"text","text":"still rendering, 40% done"}],"usage":{"cost":{"total":1}}}}' >> "$HOME/.prime/agent/sessions/sid.jsonl"
rm -f "$S/heartbeat.json"
out=$(PA_NUDGES=1 "$W" wait w 60 true)
grep -q '^NUDGE (1/1)' <<<"$out" && grep -q 'without the ## Result section' "$HOME/sent" || fail "no nudge on a reply without ## Result"
grep -q '^GATE PASSED at .*: true' <<<"$out" && [ "$(jq -r .state "$S/gate.json")" = passed ] || fail "gate pass not recorded"
[ ! -e "$PRIME_WORKERS_DIR/gate.lock" ] || fail "host-wide gate lock still taken"
# 2026-11-09: a ## Result that says work is still running is nudged too; a BLOCKED one is not
printf '%s\n' '{"type":"message","message":{"role":"assistant","model":"m","stopReason":"stop","content":[{"type":"text","text":"## Result\nCommitted. The backend gate is still running; the branch has not yet been pushed.\n## Open questions\nnone"}],"usage":{"cost":{"total":1}}}}' >> "$HOME/.prime/agent/sessions/sid.jsonl"
out=$(PA_NUDGES=1 "$W" wait w 60)
grep -q '^NUDGE (1/1): its ## Result says work is still running' <<<"$out" && grep -q 'Block on it now' "$HOME/sent" || fail "still-running Result not nudged"
grep -q '^WARN: its ## Result says work is still running' <<<"$out" || fail "no WARN once nudges ran out"
printf '%s\n' '{"type":"message","message":{"role":"assistant","model":"m","stopReason":"stop","content":[{"type":"text","text":"## Result\n**BLOCKED** pending a decision; the build is still running.\n## Open questions\nwhich?"}],"usage":{"cost":{"total":1}}}}' >> "$HOME/.prime/agent/sessions/sid.jsonl"
out=$(PA_NUDGES=1 "$W" wait w 60); grep -q NUDGE <<<"$out" && fail "BLOCKED result nudged"
printf '%s\n' "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"model\":\"m\",\"stopReason\":\"stop\",\"content\":[{\"type\":\"text\",\"text\":\"$reply\"}],\"usage\":{\"cost\":{\"total\":1}}}}" >> "$HOME/.prime/agent/sessions/sid.jsonl"
# 2026-10-29: a new question comes back at once, with no nudge and no gate
rm -f "$S/answered"; echo '{"needsInput":"which cache?"}' > "$S/heartbeat.json"; : > "$HOME/sent"
out=$(PA_NUDGES=1 "$W" wait w 60 "touch $T/gate-ran; false") || fail "needs-input wait exited nonzero"
grep -q NUDGE <<<"$out" && fail "nudged a worker that needs input"
[ "$(tail -1 <<<"$out")" = "WAIT: NEEDS INPUT: which cache?" ] && [ ! -e "$T/gate-ran" ] || fail "question not returned before the gate"
# once send answers it, the same question no longer short-circuits; the gate runs
"$W" send w "use redis" >/dev/null 2>&1
out=$(PA_NUDGES=0 "$W" wait w 60 true); grep -q '^GATE PASSED' <<<"$out" && [ "$(tail -1 <<<"$out")" = "WAIT: OK" ] || fail "answered question still short-circuited"
# idle while its own listed background job runs is not done
sleep 7 & job=$!
# 2026-11-09: expectedEnd is optional, and the worker is told to continue when the job exits
echo "{\"activeJobs\":[{\"pid\":$job,\"cmd\":\"trial\"}]}" > "$S/heartbeat.json"
t0=$(date +%s); out=$(PA_NUDGES=0 "$W" wait w 60)
grep -q 'background job is still running' <<<"$out" && [ $(( $(date +%s) - t0 )) -ge 5 ] || fail "wait returned while the worker's job ran"
grep -q "^RESUMED: its listed job exited (pid $job: trial)" <<<"$out" && grep -q "pid $job: trial) has exited" "$HOME/sent" || fail "worker not resumed when its job exited"
rm "$S/heartbeat.json"
# a slow gate: report the reply, leave the gate running, collect it on the next wait
rc=0; out=$(PA_NUDGES=0 PA_GATE_REPORT_AFTER=2 "$W" wait w 60 "sleep 8") || rc=$?
[ $rc = 3 ] && grep -q '^WAIT: QUEUED' <<<"$(tail -1 <<<"$out")" || fail "slow gate did not return WAIT: QUEUED with exit 3"
out=$("$W" status --brief | grep '^w ' || true); grep -q 'GATE running' <<<"$out" && ! grep -q 'WAITING ON YOU' <<<"$out" || fail "status --brief hides the running gate"
out=$(PA_NUDGES=0 PA_GATE_REPORT_AFTER=0 "$W" wait w 60 "sleep 8")
grep -q '^GATE: collecting' <<<"$out" && grep -q '^GATE PASSED' <<<"$out" && [ "$(tail -1 <<<"$out")" = "WAIT: OK" ] || fail "rerun did not collect the running gate"
# watch wakes when a gate left running finishes
PA_NUDGES=0 PA_GATE_REPORT_AFTER=1 "$W" wait w 60 "sleep 12" >/dev/null || true
echo busy > "$HOME/activity"; out=$("$W" watch w 1 30); grep -q '^WATCH: gate finished (exit 0)' <<<"$out" || fail "watch missed the finished gate"
rm "$HOME/activity"
# 2026-11-24: watch --gate runs the gate once the worker is idle, and reports a failing one
out=$(PA_NUDGES=0 "$W" watch --gate true w 1 30); grep -q '^WATCH: idle; running the gate' <<<"$out" && grep -q '^GATE PASSED' <<<"$out" && [ "$(tail -1 <<<"$out")" = "WAIT: OK" ] || fail "watch --gate did not run the gate"
out=$(PA_NUDGES=0 PA_GATE_RETRIES=1 "$W" watch --gate false w 1 30) && fail "watch --gate exited 0 on a failing gate"
# watch wakes on spend while busy
echo busy > "$HOME/activity"; out=$(PA_SPEND_ALERT=0 "$W" watch w 1 30); grep -q '^WATCH: spend' <<<"$out" || fail "watch spend alarm"
# 2026-11-09: watch --quiet sleeps through phase changes, but a new question still wakes it
echo '{"phase":"a"}' > "$S/heartbeat.json"; ( sleep 2; echo '{"phase":"b"}' > "$S/heartbeat.json"; sleep 3; echo '{"phase":"b","needsInput":"ok?"}' > "$S/heartbeat.json" ) &
t0=$(date +%s); out=$("$W" watch --quiet w 1 30); wait
grep -q '^WATCH: needs input' <<<"$out" && [ $(( $(date +%s) - t0 )) -ge 5 ] || fail "watch --quiet woke on a phase change or missed the question"
rm "$S/heartbeat.json"
# 2026-10-29 guards: a worker blocked on a live listed job isn't STALE until 15m past expectedEnd
sleep 60 & job=$!
echo "{\"phase\":\"smoke\",\"activeJobs\":[{\"pid\":$job,\"cmd\":\"smoke\",\"expectedEnd\":\"$(jq -nr 'now + 3600 | todate')\"}]}" > "$S/heartbeat.json"
touch -t 202610010000 "$S/heartbeat.json"
out=$("$W" heartbeat w); grep -q STALE <<<"$out" && fail "STALE while waiting on a live job before expectedEnd"
echo "{\"phase\":\"smoke\",\"activeJobs\":[{\"pid\":$job,\"cmd\":\"smoke\",\"expectedEnd\":\"$(jq -nr 'now - 3600 | todate')\"}]}" > "$S/heartbeat.json"
touch -t 202610010000 "$S/heartbeat.json"
out=$("$W" heartbeat w); grep -q STALE <<<"$out" || fail "no STALE once the job's expectedEnd has long passed"
kill $job; rm "$HOME/activity" "$S/heartbeat.json"
out=$("$W" status --brief); grep -q '^w  *idle .*WAITING ON YOU [0-9]*m' <<<"$out" || fail "idle worker not flagged WAITING ON YOU"
out=$("$W" send w "next" 2>&1); grep -q 'no wait or watch is running for w' <<<"$out" || fail "send without a waiter gave no note"
out=$("$W" inbox w "fyi" 2>&1); grep -q "won't read INBOX.md" <<<"$out" || fail "inbox to an idle worker gave no note"
out=$("$W" start w6 "$T" "task" 2>&1); grep -q "Don't add approval steps" "$HOME/sent" && grep -q 'expectedEnd' "$HOME/sent" || fail "protocol lacks the 2026-10-29 rules"
# 2026-10-29: a killed gate isn't shown as running; it reads as stopped and the worker as waiting on you
echo '{"state":"running","cmd":"x","sha":"abcdef0123","pid":999999}' > "$S/gate.json"; rm -f "$S/gate.rc"
out=$("$W" heartbeat w); grep -q 'GATE stopped at abcdef01' <<<"$out" || fail "dead gate not shown as stopped"
out=$("$W" status --brief | grep '^w '); grep -q 'WAITING ON YOU' <<<"$out" && ! grep -q 'GATE running' <<<"$out" || fail "dead gate shown as running"
# uncommitted tracked changes skip the gate and tell the worker to commit
D=$T/drepo; git init -q "$D"; echo a > "$D/f"; git -C "$D" add f; git -C "$D" commit -q -m init
SD=$T/sd; mkdir -p "$SD"; printf 'sid\t%s\t%s\n' "$D" "$SD" > "$PRIME_WORKERS_DIR/d"; echo b > "$D/f"
out=$(PA_NUDGES=0 PA_GATE_RETRIES=2 "$W" wait d 60 "touch $T/dgate") && fail "dirty tree gated"
grep -q '^GATE SKIPPED (1/2): uncommitted' <<<"$out" && [ ! -e "$T/dgate" ] && grep -q '^ M f$' "$HOME/sent" || fail "dirty tree not skipped"
# 2026-11-09: untracked files skip the gate too; ignored ones don't
git -C "$D" commit -q -am work; touch "$D/untracked"
out=$(PA_NUDGES=0 PA_GATE_RETRIES=2 "$W" wait d 60 "touch $T/dgate") && fail "untracked file gated"; grep -q '^?? untracked$' "$HOME/sent" || fail "untracked file not listed"
echo untracked > "$D/.git/info/exclude"
out=$(PA_NUDGES=0 "$W" wait d 60 "touch $T/dgate"); grep -q '^GATE PASSED' <<<"$out" && [ -e "$T/dgate" ] || fail "clean tree (ignored file only) not gated"
# the default model (lib/common.sh) and a per-worker override both reach the launch command
def=$(unset PA_PROVIDER PA_MODEL PA_THINKING; source "$(dirname "$W")/../lib/common.sh"; echo "--provider $PA_PROVIDER --model $PA_MODEL --thinking $PA_THINKING")
"$W" start m1 "$T" "task" >/dev/null 2>&1; tail -1 "$HOME/launch" | grep -qF -- "$def" || fail "default model not in the launch command"
PA_PROVIDER=px PA_MODEL=mx PA_THINKING=low "$W" start m2 "$T" "task" >/dev/null 2>&1; tail -1 "$HOME/launch" | grep -qF -- "--provider px --model mx --thinking low" || fail "model override not in the launch command"
# stats: wait appends one line per finished task, counting only what the session file gained since the task was sent
export PA_STATS_FILE=$T/stats.jsonl; SF=$HOME/.prime/agent/sessions/sid.jsonl
"$W" send w "measure me" >/dev/null 2>&1
printf '%s\n' '{"type":"compaction","usage":{"input":7,"output":1,"cost":{"total":0.25}}}' "{\"type\":\"message\",\"timestamp\":\"$(jq -nr 'now + 4 | todate')\",\"message\":{\"role\":\"assistant\",\"provider\":\"px\",\"model\":\"mx\",\"stopReason\":\"stop\",\"content\":[{\"type\":\"text\",\"text\":\"$reply\"}],\"usage\":{\"input\":10,\"output\":5,\"cacheRead\":3,\"cost\":{\"total\":0.5}}}}" >> "$SF"
out=$(PA_NUDGES=0 "$W" wait w 60 true); [ "$(tail -1 <<<"$out")" = "WAIT: OK" ] || fail "wait with stats"
[ "$(tail -n 1 "$PA_STATS_FILE" | jq -c '[.worker,.model,.in,.out,.cached,.cost,.turns,.compactions,.result,.gate,.fix_rounds]')" = '["w","px/mx",17,6,3,0.75,1,1,"ok","passed",0]' ] || fail "stats line: $(cat "$PA_STATS_FILE")"
[ "$(tail -n 1 "$PA_STATS_FILE" | jq '.ttfo_s >= 2 and .ttfo_s <= 6 and .wall_s >= 0')" = true ] || fail "stats timing: $(cat "$PA_STATS_FILE")"
n=$(wc -l < "$PA_STATS_FILE"); PA_NUDGES=0 "$W" wait w 60 >/dev/null; [ "$(wc -l < "$PA_STATS_FILE")" -eq "$n" ] || fail "second wait logged the task twice"
out=$("$W" stats w); grep -q '^w  *px/mx .* ok  *passed' <<<"$out" || fail "stats table"
# h2h: one brief, two models, two worktrees from the same commit, one stats row each; nothing merged
out=$(PA_NUDGES=0 PA_H2H="pa/one pb/two" "$W" h2h "$R" "brief" true 2>&1) || fail "h2h failed"
grep -q -- '--provider pa --model one' "$HOME/launch" && grep -q -- '--provider pb --model two' "$HOME/launch" || fail "h2h did not launch both models"
[ "$(grep -c 'WAIT: OK' <<<"$out")" = 2 ] && [ "$(grep -c '^h2h-.*passed' <<<"$out")" = 2 ] && grep -q 'diff: no committed changes' <<<"$out" || fail "h2h report"
[ "$(git -C "$R" worktree list | grep -c 'prime-h2h-')" = 2 ] || fail "h2h worktrees"
out=$(PA_H2H="a/x a/x" "$W" h2h "$R" "brief" true 2>&1) && fail "h2h accepted the same model twice"
# 2026-12-02 (v0.9.0) guards
# stray non-worker file in registry is skipped without crashing status --brief
printf 'diff --git a/x b/x\n' > "$PRIME_WORKERS_DIR/review-227.diff"
out=$("$W" status --brief 2>&1) || fail "status --brief crashed on stray file"
grep -q 'ignoring non-worker file.*review-227.diff' <<<"$out" && grep -q '^w ' <<<"$out" || fail "status stray handling"
rm "$PRIME_WORKERS_DIR/review-227.diff"
# empty assistant ack after a trailing child/async notice recovers the prior ## Result in the same task
printf '%s\n' \
  '{"type":"custom_message","customType":"agent_message","content":"[agent-message from daemon-client x] do it"}' \
  "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"model\":\"m\",\"stopReason\":\"stop\",\"content\":[{\"type\":\"text\",\"text\":\"$reply\"}]}}" \
  '{"type":"custom_message","customType":"rlm_child_terminal_notice","content":"[child-exited: completed]"}' \
  '{"type":"message","message":{"role":"assistant","model":"m","stopReason":"stop","content":[]}}' \
  > "$SF"
out=$(PA_NUDGES=0 "$W" wait w 60) || fail "trailing empty reply failed wait"
[ "$(tail -1 <<<"$out")" = "WAIT: OK" ] && grep -q '^shipped it$' <<<"$out" || fail "did not recover prior Result"
# provider/model prefix guard on start
out=$(PA_MODEL=google/gemini-4-neon "$W" start bad "$T" "task" 2>&1) && fail "accepted prefixed PA_MODEL under openai-codex"
grep -q 'includes a provider prefix' <<<"$out" || fail "wrong prefix error"
# watch is quiet by default; --verbose opts into phase-change wakes
echo busy > "$HOME/activity"
echo '{"phase":"a"}' > "$S/heartbeat.json"
( sleep 2; echo '{"phase":"b"}' > "$S/heartbeat.json"; sleep 2; echo '{"phase":"b","needsInput":"go?"}' > "$S/heartbeat.json" ) &
t0=$(date +%s); out=$("$W" watch w 1 20); wait
grep -q '^WATCH: needs input' <<<"$out" && [ $(( $(date +%s) - t0 )) -ge 4 ] || fail "default watch woke on phase change"
echo '{"phase":"a"}' > "$S/heartbeat.json"
( sleep 2; echo '{"phase":"b"}' > "$S/heartbeat.json" ) &
out=$("$W" watch --verbose w 1 20); wait
grep -q '^WATCH: phase change' <<<"$out" || fail "watch --verbose missed phase change"
rm "$HOME/activity"
# heartbeat warns on non-{pid,cmd} activeJobs and notes awaiting approval with null needsInput
echo '{"phase":"done","activeJobs":["sub-1"],"needsInput":null,"nextStep":"Await owner approval"}' > "$S/heartbeat.json"
out=$("$W" heartbeat w)
grep -q 'WARN: activeJobs has non-{pid,cmd}' <<<"$out" && grep -q 'NOTE: nextStep mentions awaiting approval/decision' <<<"$out" || fail "heartbeat schema checks"
rm "$S/heartbeat.json"
# auth expiry hint
printf '%s\n' '{"type":"message","message":{"role":"assistant","model":"m","stopReason":"error","errorMessage":"Provided authentication token is expired. Please try signing in again.","content":[]}}' >> "$SF"
out=$(PA_NUDGES=0 "$W" wait w 60) && fail "auth error exited 0"
grep -q 'hint: run /login in prime-agent' <<<"$out" || fail "missing auth expiry hint"
# stop cancels schedules and kills a live detached gate before removing the worktree
git -C "$R" worktree add -q -b prime/wg "$R.prime-wg"
SG=$T/sg; mkdir -p "$SG"; printf 'sid\t%s\t%s\t1\n' "$R.prime-wg" "$SG" > "$PRIME_WORKERS_DIR/wg"
perl -MPOSIX=setsid -e 'setsid; exec @ARGV' sleep 60 < /dev/null >/dev/null 2>&1 & gpid=$!
printf '{"state":"running","cmd":"sleep 60","sha":"abc","pid":%d}\n' "$gpid" > "$SG/gate.json"
rm -f "$HOME/cancelled"
out=$("$W" stop wg)
grep -q "stopped running gate (pid $gpid)" <<<"$out" && grep -q 'removed worktree' <<<"$out" || fail "stop gate cleanup"
! kill -0 "$gpid" 2>/dev/null || fail "detached gate still alive after stop"
[ "$(jq -r .state "$SG/gate.json")" = stopped ] || fail "gate.json not marked stopped"
[ "$(cat "$HOME/cancelled")" = j1 ] || fail "schedule not cancelled on stop"
# protocol carries v0.9.0 subagent, kernel-lockup and clean-tree rules
"$W" start w9 "$T" "task" >/dev/null 2>&1
grep -q 'never pass model= or provider= to rlm.spawn()' "$HOME/sent" \
  && grep -q 'call agent_message.send' "$HOME/sent" \
  && grep -q 'previously interrupted cell' "$HOME/sent" \
  && grep -q 'run git status --porcelain' "$HOME/sent" \
  || fail "protocol missing v0.9.0 rules"
echo "worker-cli self-check: PASS"
