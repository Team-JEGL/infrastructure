#!/usr/bin/env bash
# Tests scripts/kafka-acl-check-lib.sh and scripts/kafka-dlt-replay.sh without Docker or Kafka.
# A docker shim plays the client: it prints a chosen output, ends with a chosen status and, like
# "docker exec -i", reads all of its stdin. A timeout shim shortens the outer 90 seconds to one.
# KAFKA_ACL_CHECK_LIB, KAFKA_DLT_REPLAY and KAFKA_ACL_CHECK replace the tested files.
set -euo pipefail
exec </dev/null
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(umask 077 && mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# shellcheck disable=SC2034 # Read by the library.
name=none parallel=4 failures=0
# shellcheck source=scripts/kafka-acl-check-lib.sh
. "${KAFKA_ACL_CHECK_LIB:-scripts/kafka-acl-check-lib.sh}"
replay_script=${KAFKA_DLT_REPLAY:-scripts/kafka-dlt-replay.sh}
check_script=${KAFKA_ACL_CHECK:-scripts/kafka-acl-check.sh}

mkdir "$work/bin" "$work/records" "$work/mock"
export MOCK=$work/mock REAL_TIMEOUT
REAL_TIMEOUT=$(command -v timeout)
cat >"$work/bin/timeout" <<'MOCKED'
#!/usr/bin/env bash
shift
exec "$REAL_TIMEOUT" 1 "$@"
MOCKED
cat >"$work/bin/docker" <<'MOCKED'
#!/usr/bin/env bash
# docker exec [-i] CONTAINER /opt/kafka/bin/TOOL ARGS...
shift
if [[ ${3:-} == sh ]]; then # exec -i CONTAINER sh -c SCRIPT sh TOOL ARGS...: the tool is this shim again
  container=$2 script=$5
  shift 6
  exec sh -c "$script" sh "$0" exec "$container" "$@"
fi
stdin=''
if [[ $1 == -i ]]; then stdin=$(cat); shift; fi
tool=${2##*/}
shift 2
partition='' group='' user='' dry_run='' to='' from_file=''
while (( $# )); do
  case $1 in
    --group) group=$2 ;;
    --command-config) user=${2##*/}; user=${user%.properties} ;;
    --dry-run) dry_run=1 ;;
    --partition) partition=$2 ;;
    --topic) topic=$2 ;;
    --to-offset) to=$2 ;;
    --from-file) cat "$2" >/dev/null; stdin=$(cat "$2") from_file=1 ;; # like the tool, reads it twice
    --time) time=$2 ;;
  esac
  shift
done
if [[ -e $MOCK/grants ]]; then # a broker that enforces "USER OPERATION NAME" lines
  may() { grep -Fxq "$user $1 $2" "$MOCK/grants"; }
  case $tool in
    kafka-get-offsets.sh) for file in "$MOCK"/log.*; do echo "${file##*/log.}:0:$(wc -l <"$file")"; done ;;
    kafka-console-producer.sh)
      if may Write "$topic"; then printf '%s\n' "$stdin" >>"$MOCK/log.$topic"; else echo TopicAuthorizationException; fi ;;
    kafka-console-consumer.sh)
      if ! may Read "$topic"; then echo TopicAuthorizationException
      elif ! may Read "$group"; then echo GroupAuthorizationException
      else head -n 1 "$MOCK/log.$topic"; fi ;;
  esac
  exit
fi
case $tool in
  kafka-get-offsets.sh)
    if [[ -e $MOCK/offsets$time ]]; then cat "$MOCK/offsets$time"; exit; fi
    if [[ -e $MOCK/partitions ]]; then # one pending count per line, for the replay
      n=0
      while read -r count; do if [[ $time == -2 ]]; then count=0; fi; echo "$topic:$n:$count"; n=$((n + 1)); done <"$MOCK/partitions"
    else
      echo "$topic:0:$(<"$MOCK/offset")"
    fi
    exit ;;
  kafka-consumer-groups.sh)
    if [[ -n $to$from_file ]]; then
      if [[ -n $to ]]; then stdin=${topic/:/,},$to; fi # one partition per call, as before --from-file
      if [[ -e $MOCK/commit-error ]]; then printf '\nError: %s\n' "$(<"$MOCK/commit-error")"; exit; fi
      printf '\n%-15s %-15s %-10s %s' GROUP TOPIC PARTITION NEW-OFFSET
      while IFS=, read -r topic n offset; do
        if [[ -e $MOCK/commit-skip && $n == "$(<"$MOCK/commit-skip")" ]]; then continue; fi
        if [[ -e $MOCK/commit-lower ]]; then offset=0; fi
        echo "$topic:$n $offset" >>"$MOCK/committed"
        printf '\n%-15s %-15s %-10s %s' "$group" "$topic" "$n" "$offset"
      done <<<"$stdin"
      echo
      if [[ -e $MOCK/commit-status ]]; then
        if [[ $(<"$MOCK/commit-status") == hang ]]; then exec sleep 20; fi
        exit "$(<"$MOCK/commit-status")"
      fi
    elif [[ -n $dry_run ]]; then
      if [[ -e $MOCK/described ]]; then cat "$MOCK/described"; exit; fi
      printf '\n%-15s %-15s %-10s %s' GROUP TOPIC PARTITION NEW-OFFSET
      n=0
      while read -r count; do printf '\n%-15s %-15s %-10s %s' "$group" "$topic" "$n" "$count"; n=$((n + 1)); done <"$MOCK/partitions"
      echo
    elif [[ -e $MOCK/group ]]; then
      tee /dev/stderr <"$MOCK/group"
      if [[ $(<"$MOCK/group-status") == hang ]]; then exec sleep 20; fi
      exit "$(<"$MOCK/group-status")"
    else # Kafka 4.3 reports a group that does not exist on stdout and exits 0
      printf '\nError: Executing consumer group command failed due to org.apache.kafka.common.errors.GroupIdNotFoundException: Group %s not found.\n' "$group"
    fi
    exit ;;
esac
if [[ -e $MOCK/partitions ]]; then
  if [[ $tool == kafka-console-producer.sh ]]; then
    printf '%s\n' "$stdin" >>"$MOCK/sent"
  else
    for (( i = 1; i <= $(sed -n "$((partition + 1))p" "$MOCK/partitions"); i++ )); do printf 'p%s-%s\t{}\n' "$partition" "$i"; done
    if [[ -e $MOCK/consumer-status ]]; then
      if [[ $(<"$MOCK/consumer-status") == hang ]]; then exec sleep 20; fi
      exit "$(<"$MOCK/consumer-status")"
    fi
  fi
  exit
fi
cat "$MOCK/output"
if [[ -e $MOCK/written ]]; then echo $(($(<"$MOCK/offset") + 1)) >"$MOCK/offset"; fi
if [[ $(<"$MOCK/status") == hang ]]; then exec sleep 20; fi
exit "$(<"$MOCK/status")"
MOCKED
chmod 700 "$work"/bin/*
PATH=$work/bin:$PATH

errors=0
check() { # LABEL WANT GOT
  if [[ $2 == "$3" ]]; then printf 'ok   %s\n' "$1"; else printf 'BAD  %s: want %s, got %s\n' "$1" "$2" "$3"; errors=$((errors + 1)); fi
}
mock() { # STATUS|hang OUTPUT [written]
  rm -f "$MOCK"/*
  printf '%s\n' "$1" >"$MOCK/status"
  printf '%s\n' "$2" >"$MOCK/output"
  echo 5 >"$MOCK/offset"
  if [[ -n ${3:-} ]]; then : >"$MOCK/written"; fi
}
judged() { # pass|fail LABEL COMMAND...
  local want=$1 label=$2 got=pass
  shift 2
  failures=0
  "$@" >"$work/log" 2>&1 || failures=$((failures + 1))
  if (( failures )); then got=fail; fi
  check "$label" "$want" "$got"
}
record=$'key-1\t{"type":"test"}'
printf '%s\n' "$record" >"$work/records/t"
topic_denied='org.apache.kafka.common.errors.TopicAuthorizationException: Not authorized to access topics: [t]'
group_denied='org.apache.kafka.common.errors.GroupAuthorizationException: Not authorized to access group: g'
own_wait=$'org.apache.kafka.common.errors.TimeoutException\nProcessed a total of 0 messages'

for status in 0 1; do
  mock $status "$topic_denied"; judged pass "refused write, client status $status" expect_write deny u t "$record"
  mock $status "$topic_denied"; judged pass "refused read, client status $status" expect_read deny u t g
done
mock 0 '' written; judged pass 'allowed write' expect_write allow u t "$record"
mock 0 "$record"; judged pass 'allowed read' expect_read allow u t g
mock 0 "$group_denied"; judged pass 'refused group' expect_read deny u t g GroupAuthorizationException
for status in 124 137 143 hang; do
  mock $status "$topic_denied"; judged fail "refusal printed, then $status: write" expect_write deny u t "$record"
  mock $status "$topic_denied"; judged fail "refusal printed, then $status: read" expect_read deny u t g
  mock $status '' written; judged fail "record written, then $status" expect_write allow u t "$record"
  mock $status "$record"; judged fail "record printed, then $status" expect_read allow u t g
done
# The consumer's own --timeout-ms is not the outer timeout, but it is no refusal and no record either.
mock 0 "$own_wait"; judged fail "consumer's own wait ended, refusal wanted" expect_read deny u t g
mock 0 "$own_wait"; judged fail "consumer's own wait ended, record wanted" expect_read allow u t g
mock 0 "$record"; judged fail 'record read although refusal wanted' expect_read deny u t g
mock 0 "$topic_denied" written; judged fail 'refusal printed but the topic grew' expect_write deny u t "$record"

# Intended failures of the replay: only status 1 with the expected reason counts.
says() { printf '%s\n' "$2"; return "$1"; }
judged pass 'intended failure' refused 'Producer exit status 1[.]' says 1 'Producer exit status 1.'
judged fail 'intended failure hides a producer timeout' refused 'TopicAuth' says 1 $'TopicAuthorizationException\nProducer exit status 124.'
judged fail 'intended failure hides a killed producer' refused 'TopicAuth' says 1 $'TopicAuthorizationException\nProducer exit status 137.'
judged fail 'expected reason, but the replay timed out' refused 'TopicAuth' says 124 TopicAuthorizationException
judged fail 'failure for another reason' refused 'TopicAuth' says 1 'connection refused'
judged fail 'no failure' refused 'TopicAuth' says 0 TopicAuthorizationException

# Every job runs although each one starts a client, and a job that dies is noticed.
seq 1 18 >"$work/jobs"
mock 0 "$record"
# shellcheck disable=SC2317,SC2329 # Called by run_parallel.
job() { echo "job $1"; consume u t g; }
judged pass 'job list of 18 finishes' run_parallel "$work/jobs" list
check 'jobs run of 18' 18 "$(cat "$work"/out/* | grep -c '^job ')"
job() { echo "job $1"; if [[ $1 == 7 ]]; then kill -9 "$BASHPID"; fi; }
judged fail 'job killed before its end' run_parallel "$work/jobs" list

# Several partitions with pending records, an empty one between them.
dlt=title.award.events.user-service.dlt
replay() { bash "$replay_script" --container none --bootstrap none:0 --dlt "$dlt" "$@"; }
rm -f "$MOCK"/*
printf '%s\n' 2 0 3 1 >"$MOCK/partitions"
out=$(replay 2>&1) || true
check 'dry run lists every partition' 4 "$(grep -c '^PARTITION ' <<<"$out" || true)"
check 'dry run counts every pending record' 1 "$(grep -c ' pending=6 ' <<<"$out" || true)"
check 'dry run sends and commits nothing' none "$(cat "$MOCK/sent" "$MOCK/committed" 2>/dev/null || echo none)"
out=$(replay --execute 2>&1) || true
check 'replay reports every record' 1 "$(grep -c ' records=6 ' <<<"$out" || true)"
check 'replay sends every record once' 'p0-1 p0-2 p2-1 p2-2 p2-3 p3-1' "$(cut -f1 "$MOCK/sent" 2>/dev/null | sort | paste -sd' ' -)"
check 'replay commits every partition' "$dlt:0 2,$dlt:1 0,$dlt:2 3,$dlt:3 1" "$(sort "$MOCK/committed" 2>/dev/null | paste -sd, -)"

# The replay sends nothing unless every client it reads from ended by itself and every partition is known.
pending() { rm -f "$MOCK"/*; printf '%s\n' 2 0 3 1 >"$MOCK/partitions"; }
offsets() { printf "$dlt:%s\n" "$@"; }
sends_nothing() { # LABEL [REASON]: the replay fails, sends and commits nothing and says why
  local out status=0 got
  out=$(replay --execute 2>&1) || status=$?
  got="$(if (( status )); then echo failed; else echo succeeded; fi), $({ cat "$MOCK/sent" "$MOCK/committed" 2>/dev/null || true; } | wc -l) lines"
  if [[ $got == 'failed, 0 lines' ]] && ! grep -Eq -- "${2:-.}" <<<"$out"; then got="another reason: $(tail -n 1 <<<"$out")"; fi
  check "$1" 'failed, 0 lines' "$got"
}
for status in 124 137 143 hang; do
  pending; echo $status >"$MOCK/consumer-status"
  sends_nothing "every record printed, then $status" 'outer timeout|killed by signal'
done
pending; echo 1 >"$MOCK/consumer-status"; sends_nothing 'every record printed, then client status 1' 'client exit status 1;'
# The consumer's own wait ends with status 0 and too few records.
pending; echo "$dlt:0:9" >"$MOCK/offsets-1"; offsets 1:0 2:3 3:1 >>"$MOCK/offsets-1"
sends_nothing "consumer's own wait ended early" 'Read 2 of 9 records'

pending; offsets 0:2 1:0 2:3 >"$MOCK/offsets-1"; sends_nothing 'latest offsets miss a partition' 'latest offsets .*\[0 1 2\].*\[0 1 2 3\]'
pending; offsets 0:0 1:0 3:0 >"$MOCK/offsets-2"; sends_nothing 'earliest offsets miss a partition' 'earliest offsets .*\[0 1 3\]'
pending; offsets 0:0 1:0 2:0 >"$MOCK/offsets-2"; offsets 0:2 1:0 2:3 >"$MOCK/offsets-1"
sends_nothing 'both offset lists miss the same partition' 'the topic has \[0 1 2 3\]'
pending; offsets 0:2 1:0 2:3 2:3 3:1 >"$MOCK/offsets-1"; sends_nothing 'latest offsets list a partition twice' 'Partition 2 is listed twice'
pending; offsets 0:0 0:0 1:0 2:0 3:0 >"$MOCK/offsets-2"; sends_nothing 'earliest offsets list a partition twice' 'Partition 0 is listed twice'
pending; { offsets 0:2 1:0 2:3; echo other.dlt:3:1; } >"$MOCK/offsets-1"; sends_nothing 'latest offsets name another topic' 'Unexpected line'
table() { printf '\nGROUP TOPIC PARTITION NEW-OFFSET'; printf "\nops-dlt-replay $dlt %s 1" "$@"; echo; }
pending; table 0 1 3 >"$MOCK/described"; sends_nothing 'the broker lists a gap in the partitions' 'incomplete set'
pending; printf '\nError: Executing consumer group command failed due to TimeoutException\n' >"$MOCK/described"
sends_nothing 'the broker does not describe the topic' 'did not describe'

group() { pending; printf '%s\n' "$1" >"$MOCK/group-status"; printf '%s\n' "$2" >"$MOCK/group"; }
for status in 124 137 hang; do
  group $status "Error: Consumer group 'ops-dlt-replay' does not exist."; sends_nothing "group reported missing, then $status" 'Reading the offsets of group .*(outer timeout|killed by signal)'
done
group 0 'Error: Executing consumer group command failed due to org.apache.kafka.common.errors.TimeoutException: Timed out waiting for a node assignment.'
sends_nothing 'group lookup fails with client status 0' 'Reading the offsets of group'
group 0 'Error: Executing consumer group command failed due to org.apache.kafka.common.errors.GroupIdNotFoundException: Group ops-dlt-replay is not a classic group.'
sends_nothing 'the group is of another type' 'Reading the offsets of group'
group 0 ''; sends_nothing 'group lookup prints nothing' 'Reading the offsets of group'
sent() { { cat "$MOCK/sent" 2>/dev/null || true; } | wc -l; }
group 0 "Error: Consumer group 'ops-dlt-replay' does not exist."; replay --execute >/dev/null 2>&1 || true
check 'a missing group is a first run' 6 "$(sent)"
columns='GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG CONSUMER-ID HOST CLIENT-ID'
group 0 "$columns"$'\n'"ops-dlt-replay other.dlt 0 7 7 0 - - -"; replay --execute >/dev/null 2>&1 || true
check 'a group with offsets of another DLT only starts at the earliest offset' 6 "$(sent)"
group 0 "$columns"$'\n'"ops-dlt-replay $dlt 2 3 3 0 - - -"; replay >"$work/log" 2>&1 || true
check 'committed offsets are kept' 1 "$(grep -c ' pending=3 ' "$work/log" || true)"

# Recording the offsets: the records are out, so a failure must say that they may be sent again.
not_recorded() { # LABEL
  local out status=0 got
  out=$(replay --execute 2>&1) || status=$?
  got="$(if (( status )); then echo failed; else echo succeeded; fi), sent $(sent)"
  if grep -q '^REPLAYED' <<<"$out"; then got+=', REPLAYED'; fi
  if grep -q '^6 records were already sent to title.award.events and may be sent again' <<<"$out"; then got+=', warned'; fi
  check "$1" 'failed, sent 6, warned' "$got"
}
pending; echo 'Executing consumer group command failed due to TimeoutException' >"$MOCK/commit-error"
not_recorded 'recording fails with client status 0'
pending; echo 2 >"$MOCK/commit-skip"; not_recorded 'only some partitions are recorded'
pending; : >"$MOCK/commit-lower"; not_recorded 'other offsets are recorded'
for status in 124 137 hang; do
  pending; echo $status >"$MOCK/commit-status"; not_recorded "every offset printed, then $status"
done
pending; out=$(replay --execute 2>&1) || true
check 'recorded offsets complete the replay' 1 "$(grep -c '^REPLAYED .* records=6 ' <<<"$out" || true)"

# The write and read checks of kafka-acl-check.sh itself, against a broker that enforces the declaration.
# A check that is lost before or in a job list must fail the run, whatever the rest of it reports.
export LC_ALL=C KAFKA_ACLS_FILE=$PWD/config/kafka/acls.json
export NOTIFICATION_DELIVERY_TOPIC=mock.delivery NOTIFICATION_DLT_TOPIC=mock.dlt
export NOTIFICATION_CONSUMER_GROUP=mock-notification USER_PROFILE_DEAD_LETTER_TOPIC=mock.profile.dlt
{
  sed -n '/^first_without() {/,/^}/p' "$check_script"
  sed -n '/^echo "CASE write permissions/,/^echo "CASE dry run/p' "$check_script" | sed '$d'
} >"$work/section"
full_plan=$(bash scripts/kafka-acls.sh --plan)
# Several kafka-acls.sh calls at a time make the same calls as one at a time, and a failed one is noticed.
mkdir "$work/acls-bin"
cat >"$work/acls-bin/docker" <<'MOCKED'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$ACL_CALLS"
sleep 0.05
if [[ $* == *"${ACL_FAIL:-no such call}"* ]]; then exit 1; fi
MOCKED
chmod 700 "$work/acls-bin/docker"
apply_acls() { # MODE PARALLEL CALLS_FILE
  ACL_CALLS=$3 KAFKA_ACLS_PARALLEL=$2 PATH=$work/acls-bin:$PATH bash scripts/kafka-acls.sh "$1" \
    --container none --bootstrap none:0 --command-config none
}
for mode in --apply --remove; do
  judged pass "$mode one at a time" apply_acls $mode 1 "$work/calls$mode-1"
  judged pass "$mode four at a time" apply_acls $mode 4 "$work/calls$mode-4"
  check "$mode makes the same calls" same "$(cmp -s <(sort "$work/calls$mode-1") <(sort "$work/calls$mode-4") && echo same || echo different)"
  export ACL_FAIL=User:content-service
  judged fail "$mode with a failed call, four at a time" apply_acls $mode 4 "$work/calls"
  unset ACL_FAIL
done
eval "original_$(declare -f run_parallel)"
# shellcheck disable=SC2030,SC2031,SC2317,SC2329 # The subshell keeps its own work; the section calls the functions.
acl_checks() ( # DROP: "" or acl|consumer (a row of the plan) or write|read (a denied check of the job list)
  failures=0 lost=$1
  work=$work/acl
  rm -rf "$work" "$MOCK" && mkdir "$work" "$MOCK"
  awk -F'\t' '$1 == "ACL" { sub(/^User:/, "", $2); print $2, $5, $4 }' <<<"$full_plan" >"$MOCK/grants"
  acl_rows=$(awk -F'\t' '$1 == "ACL"' <<<"$full_plan")
  consumer_rows=$(awk -F'\t' '$1 == "CONSUMER"' <<<"$full_plan")
  mapfile -t principals < <(awk -F'\t' '{ print $2 }' <<<"$acl_rows" | sort -u)
  mapfile -t topics < <(awk -F'\t' '$3 == "--topic" { print $4 }' <<<"$acl_rows" | sort -u)
  for t in "${topics[@]}"; do : >"$MOCK/log.$t"; done
  case $lost in
    acl) acl_rows=$(grep -v $'User:ops-dlt-replay\t--topic\ttitle.award.events\tWrite' <<<"$acl_rows") ;;
    consumer) consumer_rows=$(sed '$d' <<<"$consumer_rows") ;;
  esac
  uuid() { cat /proc/sys/kernel/random/uuid; }
  has_acl() { awk -F'\t' -v p="$1" -v f="$2" -v n="$3" -v o="$4" '$2 == p && $3 == f && $4 == n && $5 == o { found = 1 } END { exit !found }' <<<"$acl_rows"; }
  run_parallel() {
    if [[ $1 == */"${lost}s" ]]; then sed -i '0,/^deny/{/^deny/d}' "$1"; fi
    original_run_parallel "$@"
  }
  # shellcheck source=/dev/null # Cut from kafka-acl-check.sh above.
  . "$work/../section"
  declare -p topics principals >/dev/null
  (( failures == 0 ))
)
judged pass 'every declared write and read check runs' acl_checks ''
lost_check() { # LABEL DROP NOT_RUN: the run fails and names the check that is missing
  local got=accepted
  # shellcheck disable=SC2031
  if ! acl_checks "$2" >"$work/log" 2>&1; then
    got='failed for another reason'
    if grep -Eq "^NOT RUN $3" "$work/log"; then got=named; fi
  fi
  check "$1" named "$got"
}
lost_check 'the plan lost a writer' acl $'write\tallow\tops-dlt-replay\ttitle.award.events$'
lost_check 'the plan lost a consumer' consumer $'read\tallow\t'
lost_check 'the write list lost a denied check' write $'write\tdeny\t'
lost_check 'the read list lost a denied check' read $'read\tdeny\t'
# The dry runs use the same comparison.
# shellcheck disable=SC2031
ran_replays() { # SED: the declared dry runs, edited, as if they were the results
  declared_checks "$KAFKA_ACLS_FILE" >"$work/declared" && grep ^replay "$work/declared" | sed "$1" >"$work/ran"
  all_declared_ran replay "$work/ran"
}
judged pass 'every declared dry run has a result' ran_replays ''
# shellcheck disable=SC2031
ran_replays 2d >"$work/log" 2>&1 || true
# shellcheck disable=SC2031
check 'a lost dry run is named' 1 "$(grep -c '^NOT RUN replay' "$work/log" || true)"

# Contract checks in kafka-acl-check.sh --contracts-only: must pass on the repository contract
# and fail if either definition-exposure event type or its definition-ID envelope is dropped.
judged pass 'kafka-acl-check --contracts-only passes' bash "$check_script" --contracts-only
contract_mutation_fails() { # LABEL JQ_FILTER
  # shellcheck disable=SC2031
  local label=$1 filter=$2 dir=$work/contract-case out status=0
  rm -rf "$dir" && mkdir -p "$dir/scripts" "$dir/config/kafka"
  cp "$check_script" scripts/kafka-acl-check-lib.sh scripts/kafka-acls.sh "$dir/scripts/"
  cp config/kafka/acls.json "$dir/config/kafka/"
  jq "$filter" config/kafka/topic-contracts.json >"$dir/config/kafka/topic-contracts.json"
  out=$(bash "$dir/scripts/kafka-acl-check.sh" --contracts-only 2>&1) || status=$?
  if (( status != 0 )) && grep -q '^FAIL definition-exposure topic contracts$' <<<"$out"; then
    check "$label" fail fail
  else
    check "$label" 'fail (FAIL definition-exposure topic contracts)' "status=$status"
  fi
}
contract_mutation_fails 'dropping badge.award.definition-exposure-changed.v1 fails' \
  '(.topics[] | select(.name == "badge.award.events").eventTypes) -= ["badge.award.definition-exposure-changed.v1"]'
contract_mutation_fails 'dropping title.award.definition-exposure-changed.v1 fails' \
  '(.topics[] | select(.name == "title.award.events").eventTypes) -= ["title.award.definition-exposure-changed.v1"]'
contract_mutation_fails 'dropping badge definition-exposure envelope override fails' \
  'del(.topics[] | select(.name == "badge.award.events").envelope.byEventType["badge.award.definition-exposure-changed.v1"])'
contract_mutation_fails 'dropping title definition-exposure envelope override fails' \
  'del(.topics[] | select(.name == "title.award.events").envelope.byEventType["title.award.definition-exposure-changed.v1"])'

if (( errors )); then printf '%s checks failed.\n' "$errors" >&2; exit 1; fi
echo 'Kafka check helpers and multi-partition replay passed.'
