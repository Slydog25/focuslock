#!/bin/zsh
# Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
# Exercises the pure functions in src/focuslock.
#   tests/cli.zsh check            Run the fixture tests in tests/fixtures
#   tests/cli.zsh domain|phrase    Read escaped inputs on stdin, print one result per line
#   tests/cli.zsh phase            Read "FOCUS BREAK START NOW" lines, print "PHASE ROUND END"
# Escapes in inputs: \t \n \r \\ \uXXXX (decoded like zsh's echo).
emulate -L zsh
set -uo pipefail
HERE="${0:A:h}"
FOCUSLOCK_NO_MAIN=1 source "$HERE/../src/focuslock"
set +e

# normalise_domain exits on a bad domain, so run it in a subshell. Prints "-" when rejected.
domain_of() {
  local out
  if out=$(normalise_domain "$1" 2>/dev/null); then
    printf '%s\n' "$out"
  else
    printf -- '-\n'
  fi
}

phrase_of() { printf '%s\n' "$(normalise_phrase "$1")"; }

fails=0 total=0
expect() {  # NAME INPUT GOT WANT
  (( total++ ))
  if [[ "$3" != "$4" ]]; then
    (( fails++ ))
    printf 'FAIL %s: input %s\n  got:  %s\n  want: %s\n' "$1" "${(q+)2}" "${(q+)3}" "${(q+)4}"
  fi
}

check_pairs() {  # KIND FILE
  local kind=$1 file=$2 line raw want got
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == \#* || -z "$line" ]] && continue
    raw="${(g::)${line%%$'\t'*}}"
    want="${(g::)${line#*$'\t'}}"
    if [[ $kind == domain ]]; then got=$(domain_of "$raw"); else got=$(phrase_of "$raw"); fi
    expect "$kind" "$raw" "$got" "$want"
  done < "$file"
}

check_phases() {
  local f b s n p r e got
  while read -r f b s n p r e; do
    [[ "$f" == \#* || -z "$f" ]] && continue
    got=$(pomodoro_phase "$f" "$b" "$s" "$n")
    expect phase "$f $b $s $n" "$got" "$p $r $e"
  done < "$HERE/fixtures/pomodoro.tsv"
}

case "${1:-check}" in
  check)
    check_pairs domain "$HERE/fixtures/domains.tsv"
    check_pairs phrase "$HERE/fixtures/phrases.tsv"
    check_phases
    print "zsh CLI: $(( total - fails ))/$total passed"
    (( fails == 0 ))
    ;;
  domain|phrase)
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ $1 == domain ]]; then domain_of "${(g::)line}"; else phrase_of "${(g::)line}"; fi
    done
    ;;
  phase)
    while read -r f b s n; do pomodoro_phase "$f" "$b" "$s" "$n"; done
    ;;
  *) print -u2 "Unknown mode: $1"; exit 2 ;;
esac
