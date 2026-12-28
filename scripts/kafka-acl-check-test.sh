#!/usr/bin/env bash
# Tests scripts/kafka-acl-check-lib.sh and scripts/kafka-dlt-replay.sh without Docker or Kafka.
# A docker shim plays the client: it prints a chosen output, ends with a chosen status and, like
# "docker exec -i", reads all of its stdin. A timeout shim shortens the outer 90 seconds to one.
# KAFKA_ACL_CHECK_LIB and KAFKA_DLT_REPLAY replace the tested files.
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
stdin=''
if [[ $1 == -i ]]; then stdin=$(cat); shift; fi
tool=${2##*/}
shift 2
partition=''
while (( $# )); do
  case $1 in
    --partition) partition=$2 ;;
    --topic) topic=$2 ;;
    --to-offset) to=$2 ;;
    --time) time=$2 ;;
  esac
  shift
done
case $tool in
  kafka-get-offsets.sh)
    if [[ -e $MOCK/partitions ]]; then # one pending count per line, for the replay
      n=0
      while read -r count; do if [[ $time == -2 ]]; then count=0; fi; echo "$topic:$n:$count"; n=$((n + 1)); done <"$MOCK/partitions"
    else
      echo "$topic:0:$(<"$MOCK/offset")"
    fi
    exit ;;
  kafka-consumer-groups.sh)
    if [[ -n ${to:-} ]]; then echo "$topic $to" >>"$MOCK/committed"; fi
    exit ;;
esac
if [[ -e $MOCK/partitions ]]; then
  if [[ $tool == kafka-console-producer.sh ]]; then
    printf '%s\n' "$stdin" >>"$MOCK/sent"
  else
    for (( i = 1; i <= $(sed -n "$((partition + 1))p" "$MOCK/partitions"); i++ )); do printf 'p%s-%s\t{}\n' "$partition" "$i"; done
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

if (( errors )); then printf '%s checks failed.\n' "$errors" >&2; exit 1; fi
echo 'Kafka check helpers and multi-partition replay passed.'
