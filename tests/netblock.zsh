#!/bin/zsh
# Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
# Tests the website blocker's logic (src/focuslock-netblock) on temporary files, without root.
emulate -L zsh
set -uo pipefail
# As root the helper ignores the test paths and would edit the real /etc/hosts
(( EUID != 0 )) || { print -u2 "Run the website blocker tests as a normal user, not root"; exit 1; }
HERE="${0:A:h}"
NB="$HERE/../src/focuslock-netblock"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export FL_NB_TEST=1 FL_NB_HOSTS="$T/hosts" FL_NB_STATE="$T/state"
HOME_DIR="$T/home"; DIR="$HOME_DIR/Library/Application Support/FocusLock"
mkdir -p "$DIR"
UID_=$(id -u)
print -r -- $'127.0.0.1 localhost\n255.255.255.255 broadcasthost' > "$T/hosts"
ORIG=$(cat "$T/hosts")
CODE=1234567890
CODEHASH=$(printf %s $CODE | shasum -a 256 | cut -d' ' -f1)
fails=0 total=0
expect() {  # NAME COND_RESULT(0/1)
  (( total++ ))
  if (( $2 != 0 )); then (( fails++ )); print "FAIL $1"; fi
}
settime() { touch -t "$(date -r $2 +%Y%m%d%H%M.%S)" "$1"; }   # FILE EPOCH
step() { FL_NB_NOW=$1 zsh "$NB" once "$HOME_DIR" "$UID_"; }
blocked() { grep -q "^0.0.0.0 $1\$" "$T/hosts"; }
request() {  # SESSION END [POM] HOSTS...
  local s=$1 e=$2 p=$3; shift 3
  { print "session $s"; print "end $e"; [[ -n $p ]] && print "pomodoro $p"
    print "codehash $CODEHASH"; print "passes 1"; for h in "$@"; do print "host $h"; done } > "$DIR/netblock"
}

request 1000 5000 "" reddit.com youtube.com
step 1000; blocked reddit.com; expect "blocks listed site" $?
blocked www.youtube.com; expect "blocks www subdomain" $?
grep -q '^127.0.0.1 localhost$' "$T/hosts"; expect "keeps other lines" $?

rm -f "$DIR/netblock"; step 1100; blocked reddit.com; expect "deleting the request doesn't end it" $?
request 1000 4000 "" reddit.com; step 1200; blocked youtube.com; expect "a shorter, smaller request is refused" $?
grep -q '^end 5000$' "$T/state/active"; expect "end kept" $?
request 1000 6000 "" reddit.com youtube.com x.com; step 1300; blocked x.com; expect "a longer, larger request is taken" $?
request 1000 7000 "1500 300 2 1000" reddit.com youtube.com x.com; step 1400
grep -q '^pomodoro' "$T/state/active"; (( $? != 0 )); expect "adding breaks is refused" $?

print wrong > "$DIR/netblock-unlock"; step 1500; blocked reddit.com; expect "wrong token ignored" $?
print $CODE > "$DIR/netblock-unlock"; touch "$DIR/netblock-unlock"; step 1600
blocked reddit.com; (( $? != 0 )); expect "right code ends it" $?
[[ "$(cat "$T/hosts")" == "$ORIG" ]]; expect "hosts restored exactly" $?
step 1700; blocked reddit.com; (( $? != 0 )); expect "same session not taken again" $?

# Time up, and Pomodoro breaks
rm -f "$DIR/netblock-unlock"
request 2000 3000 "" a.com; step 2000; blocked a.com; expect "new session" $?
step 3000; blocked a.com; (( $? != 0 )); expect "ends at its end time" $?
NOW=$(date +%s)
request 3001 $(( NOW + 4000 )) "100 50 3 $NOW" b.com
step $(( NOW + 10 )); blocked b.com; expect "focus phase blocks" $?
step $(( NOW + 120 )); blocked b.com; (( $? != 0 )); expect "break unblocks" $?
step $(( NOW + 160 )); blocked b.com; expect "next focus blocks again" $?

# Emergency pass: one a week
print pass > "$DIR/netblock-unlock"; settime "$DIR/netblock-unlock" $(( NOW + 165 )); step $(( NOW + 170 ))
blocked b.com; (( $? != 0 )); expect "pass ends it" $?
request 3002 $(( NOW + 4000 )) "" c.com; rm -f "$DIR/netblock-unlock"; step $(( NOW + 180 ))
print pass > "$DIR/netblock-unlock"; settime "$DIR/netblock-unlock" $(( NOW + 185 )); step $(( NOW + 190 ))
blocked c.com; expect "second pass in a week refused" $?

# Clock set forward: the lock moves its session later and the blocker follows
rm -rf "$T/state" "$DIR/netblock-unlock"; request 4000 9000 "100 50 3 4000" d.com; step 4000; blocked d.com; expect "pomodoro block starts" $?
request 4000 9600 "100 50 3 4600" d.com; step 4100
grep -q '^pomodoro 100 50 3 4600$' "$T/state/active"; expect "pomodoro moved with the end is taken" $?
request 4000 9700 "100 50 3 4800" d.com; step 4200
grep -q '^pomodoro 100 50 3 4600$' "$T/state/active"; expect "pomodoro moved more than the end is refused" $?
request 4100 4300 "" e.com; rm -rf "$T/state"; step 4100; blocked e.com; expect "short block starts" $?
step 4400; blocked e.com; (( $? != 0 )); expect "short block ends at its time" $?
request 4100 5000 "" e.com; step 4410; blocked e.com; expect "same session taken again after time up, moved later" $?

# Bad input is ignored
{ print "session 9"; print "end 99999999999"; print "codehash $CODEHASH"; print 'host evil.com;rm -rf /'; print 'host ../x' } > "$DIR/netblock"
rm -rf "$T/state"; step 5000; [[ -f "$T/state/active" ]]; (( $? != 0 )); expect "no valid hosts: nothing taken" $?

print "netblock: $(( total - fails ))/$total passed"
(( fails == 0 ))
