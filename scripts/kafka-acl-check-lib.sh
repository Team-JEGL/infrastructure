#!/usr/bin/env bash
# Kafka client helpers of scripts/kafka-acl-check.sh, tested without a broker by
# scripts/kafka-acl-check-test.sh. scripts/kafka-dlt-replay.sh uses ended_by_itself and end_reason.
# The caller sets:
#   work      private directory with records/<topic>
#   name      broker container
#   parallel  most jobs of run_parallel at a time
#   failures  failure count
# shellcheck disable=SC2154 # Set by the caller.

pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }

# Both return the status of the client: 124 when the outer timeout ended it, 128 or more when a signal did.
kafka() { # USER TOOL ARGS...: never reads the caller's stdin, which may be a job list
  local user=$1 tool=$2
  shift 2
  timeout 90 docker exec "$name" "/opt/kafka/bin/$tool" --bootstrap-server localhost:9092 \
    --command-config "/tmp/$user.properties" "$@" </dev/null
}
kafka_stdin() { # USER TOOL ARGS...: passes the caller's stdin to the client
  local user=$1 tool=$2
  shift 2
  timeout 90 docker exec -i "$name" "/opt/kafka/bin/$tool" --bootstrap-server localhost:9092 \
    --command-config "/tmp/$user.properties" "$@"
}
total() { # TOPIC: sum of end offsets, read as admin; -1 and a non-zero status when the client fails
  local out status=0
  out=$(kafka admin kafka-get-offsets.sh --topic "$1" --time -1) || status=$?
  if (( status != 0 )); then
    printf 'Reading the offsets of %s: %s\n' "$1" "$(end_reason "$status")" >&2
    echo -1
    return "$status"
  fi
  awk -F: '{ s += $3 } END { print s + 0 }' <<<"$out"
}
produce() { # USER TOPIC RECORD(key<TAB>value): prints the client output and returns its status
  kafka_stdin "$1" kafka-console-producer.sh --topic "$2" \
    --reader-property parse.key=true --reader-property key.separator=$'\t' \
    --producer-property acks=all --producer-property max.block.ms=10000 \
    --producer-property delivery.timeout.ms=15000 --producer-property request.timeout.ms=10000 <<<"$3" 2>&1
}
# --timeout-ms ends the consumer's own wait for a record: the tool then exits by itself, well before
# the outer 90 seconds. Only a client that hangs reaches the outer timeout.
consume() { # USER TOPIC GROUP: prints the first record as key<TAB>value plus client output, returns the status
  kafka "$1" kafka-console-consumer.sh --topic "$2" --group "$3" --from-beginning \
    --max-messages 1 --timeout-ms 20000 \
    --formatter-property print.key=true --formatter-property key.separator=$'\t' 2>&1
}

ended_by_itself() { (( $1 != 124 && $1 < 128 )); } # STATUS: neither the outer timeout nor a signal ended the client
end_reason() { # STATUS
  if (( $1 == 124 )); then
    echo 'ended by the outer timeout (status 124)'
  elif (( $1 >= 128 )); then
    echo "killed by signal $(($1 - 128)) (status $1)"
  else
    echo "client exit status $1"
  fi
}
# Judge how the client ended before its output: an allowed call exits 0, a refused one exits 0 or 1
# by itself. A refusal or a record printed by a client that was then killed proves nothing.
write_verdict() { # allow|deny STATUS OUTPUT
  if [[ $1 == allow ]]; then
    (( $2 == 0 )) && ! grep -q 'Exception' <<<"$3"
  else
    (( $2 == 0 || $2 == 1 )) && grep -q 'TopicAuthorizationException' <<<"$3"
  fi
}
read_verdict() { # allow|deny STATUS OUTPUT TOPIC [REFUSAL]
  if [[ $1 == allow ]]; then
    (( $2 == 0 )) && grep -Fxq -f "$work/records/$4" <<<"$3"
  else
    (( $2 == 0 || $2 == 1 )) && ! grep -Fxq -f "$work/records/$4" <<<"$3" &&
      grep -Eq "${5:-(Topic|Group)AuthorizationException}" <<<"$3"
  fi
}
first_exception() { grep -m1 -o '[A-Za-z]*Exception[^ ]*' <<<"$1" || echo 'no exception'; } # OUTPUT

expect_write() { # allow|deny USER TOPIC RECORD
  local want=$1 user=$2 t=$3 before after output status=0
  before=$(total "$t")
  output=$(produce "$user" "$t" "$4") || status=$?
  after=$(total "$t")
  if write_verdict "$want" "$status" "$output" && (( before >= 0 && after == before + (${#want} == 5) )); then
    if [[ $want == allow ]]; then pass "$user may write $t"; else pass "$user is denied write on $t"; fi
  else
    fail "$user $want write $t (offsets $before -> $after): $(end_reason "$status"), $(first_exception "$output")"
  fi
}
expect_read() { # allow|deny USER TOPIC GROUP [REFUSAL]
  local want=$1 user=$2 t=$3 g=$4 output status=0
  output=$(consume "$user" "$t" "$g") || status=$?
  if read_verdict "$want" "$status" "$output" "$t" "${@:5}"; then
    if [[ $want == allow ]]; then pass "$user may read $t as $g"; else pass "$user is denied read on $t as $g"; fi
  else
    fail "$user $want read $t as $g: $(end_reason "$status"), $(first_exception "$output")"
  fi
}
refused() { # REASON COMMAND...: the command fails by itself with status 1 and prints REASON
  local reason=$1 output status=0
  shift
  output=$("$@" 2>&1) || status=$?
  # kafka-dlt-replay.sh reports how its clients ended; a killed client is not the wanted failure.
  if (( status == 1 )) && grep -Eq "$reason" <<<"$output" &&
    ! grep -Eq 'Producer exit status ([2-9]|[0-9]{2,})[.]|ended by the outer timeout|killed by signal' <<<"$output"; then
    return 0
  fi
  printf 'Expected "%s" but got: %s\n%s\n' "$reason" "$(end_reason "$status")" "$(tail -n 5 <<<"$output")"
  return 1
}

finished_all() { # LABEL PLANNED FINISHED
  if (( $2 > 0 && $2 == $3 )); then
    pass "$1: planned $2, finished $3"
  else
    fail "$1: planned $2, finished $3"
  fi
}
# Runs "job <line>" for every line of JOB_FILE, at most $parallel at a time. The list is read from its
# own descriptor and jobs get no stdin, so no job can take lines from it. Output is in $work/out/<n>;
# $work/done/<n> holds the job's status and exists only when the job ran to its end.
run_parallel() { # JOB_FILE LABEL
  local n=0 line status planned
  planned=$(wc -l <"$1")
  rm -rf "$work/out" "$work/done" && mkdir "$work/out" "$work/done"
  while IFS= read -r line <&3; do
    n=$((n + 1))
    {
      status=0
      job "$line" || status=$?
      printf '%s\n' "$status" >"$work/done/$n"
    } >"$work/out/$n" 2>&1 </dev/null 3<&- &
    while (( $(jobs -rp | wc -l) >= parallel )); do wait -n || true; done
  done 3<"$1"
  wait
  finished_all "$2" "$planned" "$(find "$work/done" -type f | wc -l)"
}

# The checks that the ACL declaration asks for, read from the declaration itself and not from the plan
# of kafka-acls.sh or a job list, so a check lost on that way is noticed. Tab-separated:
#   write   allow|deny  USER  TOPIC           every writer; one denied user per topic
#   read    allow|deny  USER  TOPIC  GROUP    every consumer; one denied user per consumer; every
#                                             consumer principal in the group "acl-check-undeclared-group"
#   replay  allow       USER  DLT  SOURCE     every replayable DLT
# A denied user is the first one without the permission; for writes one that may read the topic goes first.
declared_checks() { # ACLS_FILE
  jq -er '
    def text: if type == "string" then . else ($ENV[.env] // error("unset " + .env)) + (.suffix // "") end;
    .principals as $p | def user: $p[.] // error("unknown principal " + .) | ltrimstr("User:");
    [.topics[] | (.name | text) as $t | .consumers[] |
      {user: (.principal | user), topic: $t, group: (.group | text), dlt: (.deadLetter // null | if . then text else . end)}] as $consumers |
    (.dltReplay.principal | user) as $replayer |
    [.dltReplay.deadLetters[] as $d | {dlt: $d, source: ($consumers[] | select(.dlt == $d) | .topic)}] as $replays |
    ([.topics[] | (.name | text) as $t | .producers[] | [user, $t]] +
      [$consumers[] | select(.dlt) | [.user, .dlt]] + [$replays[] | [$replayer, .source]] | unique) as $writes |
    ([$consumers[] | [.user, .topic]] + [$replays[] | [$replayer, .dlt]] | unique) as $reads |
    ($writes + $reads | map(.[0]) | unique) as $users |
    def without($grants; $t): [$users[] | select([., $t] | IN($grants[]) | not)];
    ($writes[] | ["write", "allow"] + .),
    ($writes + $reads | map(.[1]) | unique[] as $t | without($writes; $t) as $denied |
      ["write", "deny", (first($denied[] | select([., $t] | IN($reads[]))) // $denied[0]), $t]),
    ($consumers[] | ["read", "allow", .user, .topic, .group], ["read", "deny", without($reads; .topic)[0], .topic, .group]),
    ($consumers | group_by(.user)[] | ["read", "deny", .[0].user, (map(.topic) | min), "acl-check-undeclared-group"]),
    ($replays[] | ["replay", "allow", $replayer, .dlt, .source]) | @tsv
  ' "$1" | sort -u
}
# Compares the declared checks of one kind with those that have a result, one line each in FILE.
all_declared_ran() { # KIND FILE
  local missing extra
  missing=$(comm -23 <(grep "^$1"$'\t' "$work/declared") <(sort -u "$2"))
  extra=$(comm -13 <(grep "^$1"$'\t' "$work/declared") <(sort -u "$2"))
  if [[ -s $2 && -z $missing && -z $extra ]]; then
    pass "$1 checks equal the ACL declaration ($(sort -u "$2" | wc -l))"
  else
    fail "$1 checks differ from the ACL declaration"
    [[ -z $missing ]] || awk '{ print "NOT RUN " $0 }' <<<"$missing"
    [[ -z $extra ]] || awk '{ print "NOT DECLARED " $0 }' <<<"$extra"
  fi
}
