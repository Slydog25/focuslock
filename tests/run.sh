#!/bin/zsh
# Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
# Run all tests. Usage: tests/run.sh [--no-swift]
#   1. Fixture tests for the zsh CLI (tests/cli.zsh) and the Swift core (tests/swift/main.swift)
#   2. Agreement: feed the same generated inputs to both and require identical output
# --no-swift skips everything that needs swiftc (for machines without Xcode tools).
emulate -L zsh
set -euo pipefail
cd "${0:A:h}/.."
# The CLI's lowercasing follows the locale; Terminal on macOS uses UTF-8
export LC_ALL=en_US.UTF-8
locale -a 2>/dev/null | grep -qi '^en_US\.utf-\?8$' || export LC_ALL=C.UTF-8

swift=1
[[ "${1:-}" == --no-swift ]] && swift=0
OUT=build/tests; mkdir -p $OUT
rc=0

print "== zsh CLI fixtures"
tests/cli.zsh check || rc=1

print "== Website blocker"
tests/netblock.zsh || rc=1

if (( swift )); then
  print "== Swift core fixtures"
  swiftc -swift-version 5 src/Core.swift src/Plans.swift tests/swift/main.swift -o $OUT/core-tests
  $OUT/core-tests check tests/fixtures || rc=1
fi

# Inputs for the agreement check: every fixture input plus deterministic random ones built
# from pieces that have tripped up one side or the other.
gen_inputs() {  # KIND
  local kind=$1 line i j n
  local file=tests/fixtures/${kind}s.tsv
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == \#* || -z "$line" ]] && continue
    print -r -- "${line%%$'\t'*}"
  done < $file
  local -a pieces
  if [[ $kind == domain || $kind == site ]]; then
    pieces=(a B z 0 9 - . .. / '?' '#' : 8080 @ _ ' ' '\t' '\n' www. WWW. com org co.uk
            http:// HTTPS:// :// ' ' 'É' x-y)
  else
    pieces=(a B Z q 7 "'" '"' ' ' '  ' '\t' '\n' '\r' ' ' ' ' '　' ' '
            '‘' '’' '“' '”' 'É' 'é' 'Ç' 'Ü' open SESAME)
  fi
  RANDOM=42
  for (( i = 0; i < 400; i++ )); do
    n=$(( RANDOM % 8 + 1 )); line=""
    for (( j = 0; j < n; j++ )); do line+=${pieces[RANDOM % $#pieces + 1]}; done
    print -r -- "$line"
  done
  [[ $kind == domain || $kind == site ]] || return 0
  # Mostly valid URLs with a twist, so the agreement check covers accepted domains too
  local -a pre=('' '' 'https://' 'HTTP://' 'www.' 'https://www.' ' ' '\t' 'a://b://')
  local -a host=(example.com Docs.Google.COM my-site.io sub.a.b.co.uk 127.0.0.1 x.y)
  local -a post=('' '' '/' '/p/q' '?a=b' '#f' ':443' '.' '..' ' ' '\n' '/?r=http://z.com' '@x.com'
                 '/Shorts' '//a//b/' '/a b' '/%20' '/x?y=/z' ':8080/p/' '/a;b=c' '/É')
  for (( i = 0; i < 300; i++ )); do
    print -r -- "${pre[RANDOM % $#pre + 1]}${host[RANDOM % $#host + 1]}${post[RANDOM % $#post + 1]}"
  done
}

gen_phases() {
  local line i f b s
  while IFS= read -r line; do
    [[ "$line" == \#* || -z "$line" ]] && continue
    print -r -- "${${(z)line}[1,4]}"
  done < tests/fixtures/pomodoro.tsv
  RANDOM=7
  for (( i = 0; i < 400; i++ )); do
    f=$(( RANDOM % 10791 + 10 )); b=$(( RANDOM % 3591 + 10 )); s=$(( 1765000000 + RANDOM ))
    print -r -- "$f $b $s $(( s - 120 + (RANDOM * 4) % (4 * (f + b) + 240) ))"
  done
}

if (( swift )); then
  print "== Agreement between src/focuslock and src/Core.swift"
  for kind in domain site phrase phase; do
    if [[ $kind == phase ]]; then gen_phases > $OUT/$kind.in; else gen_inputs $kind > $OUT/$kind.in; fi
    tests/cli.zsh $kind < $OUT/$kind.in > $OUT/$kind.zsh.out
    $OUT/core-tests $kind < $OUT/$kind.in > $OUT/$kind.swift.out
    if diff_out=$(paste -d '\n' $OUT/$kind.in $OUT/$kind.zsh.out $OUT/$kind.swift.out \
                  | awk 'NR%3==1{i=$0} NR%3==2{z=$0} NR%3==0 && z!=$0 {print "input " i "\n  zsh:   " z "\n  swift: " $0}'); \
       [[ -z "$diff_out" ]] && cmp -s $OUT/$kind.zsh.out $OUT/$kind.swift.out; then
      print "$kind: $(wc -l < $OUT/$kind.in | tr -d ' ') inputs agree"
    else
      print "FAIL $kind: zsh and Swift disagree"
      print -r -- "$diff_out" | head -40
      rc=1
    fi
  done
fi

(( rc == 0 )) && print "ALL TESTS PASSED" || print "TESTS FAILED"
exit $rc
