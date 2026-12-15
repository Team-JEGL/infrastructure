#!/usr/bin/env bash
# Offline checks for mn56_sc_verify_admin_totp (scripts/mn56-social-content-e2e.sh).
# No Docker, no Auth: the TOTP generator, the HTTP call and the clock are mocks.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# shellcheck source=scripts/mn56-social-content-e2e.sh
source scripts/mn56-social-content-e2e.sh
sc_work=$work issuer=https://auth.invalid

# Mocks. Each queue is a file with one value per line, consumed in order.
# steps: what mn56_sc_totp prints; statuses: what the verify POST returns;
# clock: what "date +%s" returns. calls counts the verify POSTs. Cases that
# must not retry still queue an accepting second attempt, so a retry would show.
pop() { local first; first=$(head -n 1 "$work/$1"); sed -i 1d "$work/$1"; printf '%s' "$first"; }
mn56_sc_totp() { local step; step=$(pop steps); [[ -n $step ]] || return 1; printf '%s' "$step"; }
auth_call() { echo x >>"$work/calls"; pop statuses; }
date() { pop clock; }

failures=0
# case NAME EXPECTED_RC EXPECTED_CALLS STEPS STATUSES CLOCK
case_() {
  local name=$1 want_rc=$2 want_calls=$3 rc=0 calls
  printf '%b' "$4" >"$work/steps"; printf '%b' "$5" >"$work/statuses"; printf '%b' "$6" >"$work/clock"
  : >"$work/calls"
  mn56_sc_verify_admin_totp >/dev/null 2>&1 || rc=$?
  calls=$(wc -l <"$work/calls")
  if { [[ $want_rc == 0 && $rc == 0 ]] || [[ $want_rc != 0 && $rc != 0 ]]; } && [[ $calls == "$want_calls" ]]; then
    printf 'PASS %s\n' "$name"
  else
    printf 'FAIL %s (rc=%s calls=%s, expected rc %s calls=%s)\n' "$name" "$rc" "$calls" "$want_rc" "$want_calls"
    failures=$((failures + 1))
  fi
}

s=60000000          # a TOTP step; its first second is s * 30
next=$(( (s + 1) * 30 ))
case_ 'accepted at once: one verify'                      0 1 "$s\n" '200\n' ''
case_ 'rejected, clock moved to the next step: one retry' 0 2 "$s\n$((s + 1))\n" '401\n200\n' "$next\n"
case_ 'rejected within the same step: no retry'           1 1 "$s\n$((s + 1))\n" '401\n200\n' "$((s * 30 + 5))\n"
case_ 'rejected, clock two steps on: no retry'            1 1 "$s\n$((s + 1))\n" '401\n200\n' "$((next + 30))\n"
case_ 'locked (429): no retry'                            1 1 "$s\n$((s + 1))\n" '429\n200\n' "$next\n"
case_ 'retry rejected too: fails after two verifies'       1 2 "$s\n$((s + 1))\n" '401\n401\n' "$next\n$((next + 1))\n"
case_ 'retry code from an unexpected step: not sent'      1 1 "$s\n$((s + 2))\n" '401\n200\n' "$next\n"
case_ 'TOTP generation failure: nothing sent'             1 0 '' '' ''

if (( failures > 0 )); then printf '%s check(s) failed.\n' "$failures"; exit 1; fi
echo 'All TOTP retry checks passed.'
