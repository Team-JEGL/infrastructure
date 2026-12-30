#!/usr/bin/env bash
# Isolated check of config/kafka/acls.json, scripts/kafka-acls.sh and scripts/kafka-dlt-replay.sh
# for every declared topic. Starts a throwaway broker (the pinned image of compose.yaml) with
# --network none, SASL_PLAINTEXT/PLAIN, StandardAuthorizer and allow.everyone.if.no.acl.found=false.
# Passwords are random per run and never leave the temporary directory and the container.
# Env-named topics and groups get check-only names. Needs docker, jq and openssl.
# Removes the container on exit.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
# shellcheck source=scripts/kafka-acl-check-lib.sh
. scripts/kafka-acl-check-lib.sh
# Ignore inherited file overrides and Compose project settings, including in replay subprocesses.
unset KAFKA_ACLS_FILE KAFKA_TOPIC_CONTRACTS COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES
unset USER_BADGE_AWARD_CONSUMER_GROUP USER_TITLE_AWARD_CONSUMER_GROUP
unset USER_BADGE_AWARD_DEAD_LETTER_TOPIC USER_TITLE_AWARD_DEAD_LETTER_TOPIC
export LC_ALL=C
# Check-only values for the names that environments configure.
export NOTIFICATION_DELIVERY_TOPIC=acl-check.notification.delivery
export NOTIFICATION_DLT_TOPIC=acl-check.notification.dlt
export NOTIFICATION_CONSUMER_GROUP=acl-check-notification
export USER_PROFILE_DEAD_LETTER_TOPIC=acl-check.user-profile.dlt
parallel=${KAFKA_ACL_CHECK_PARALLEL:-4}
[[ $parallel =~ ^[1-9][0-9]*$ ]] || { echo "Invalid check parallelism" >&2; exit 2; }
topic=title.award.events
dlt=title.award.events.user-service.dlt
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --contracts-only ) ]]; then
  echo "Usage: $0 [--contracts-only]" >&2
  exit 2
fi

# Exercise the default apply path without contacting Docker. Never inherit a custom ACL file.
work=$(umask 077 && mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/mock"
cat >"$work/mock/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$ACL_CALLS"
SH
chmod 700 "$work/mock/docker"
jq -e '.productionDisabledServices == ["community-service"]' config/kafka/topic-contracts.json >/dev/null ||
  { echo "FAIL Community production disablement missing" >&2; exit 1; }
jq -e '(.principals | has("community-service") | not)' config/kafka/acls.json >/dev/null
default_plan=$(bash scripts/kafka-acls.sh --plan)
# Compare resolved identities, including grants from other topic and DLT entries.
awk -F'\t' '$1 == "ACL" && (($3 == "--topic" && $4 == "user.profile.events") ||
  ($3 == "--group" && $4 == "social-service-profile")) {print $2, $3, $4, $5}' \
  <<<"$default_plan" | sort >"$work/profile"
diff -u - "$work/profile" <<'EXPECTED'
User:social-service --group social-service-profile Read
User:social-service --topic user.profile.events Describe
User:social-service --topic user.profile.events Read
User:user-service --topic user.profile.events Describe
User:user-service --topic user.profile.events Write
EXPECTED
echo "PASS production Community disabled and exact default profile grants verified"
# Everything activity-service holds, and everyone who may touch its topic or group. No DLT, no Create.
awk -F'\t' '$1 == "ACL" && ($2 == "User:activity-service" || $4 == "activity.record.events" ||
  $4 == "activity-content-reference") {print $2, $3, $4, $5}' <<<"$default_plan" | sort >"$work/activity"
diff -u - "$work/activity" <<'EXPECTED'
User:activity-service --group activity-content-reference Read
User:activity-service --topic activity.record.events Describe
User:activity-service --topic activity.record.events Write
User:activity-service --topic content.catalog.events Describe
User:activity-service --topic content.catalog.events Read
EXPECTED
echo "PASS exact activity-service grants verified"
ACL_CALLS="$work/calls" PATH="$work/mock:$PATH" bash scripts/kafka-acls.sh --apply \
  --container none --bootstrap none:0 --command-config none >/dev/null
if grep -q 'community' "$work/calls" || grep -q 'community' <<<"$default_plan"; then
  echo "FAIL Community must not be in the default ACLs" >&2
  exit 1
fi
grep -F 'User:social-service ' "$work/calls" | grep -F -- '--operation Describe' | grep -Fq -- '--topic user.profile.events'
grep -F 'User:social-service ' "$work/calls" | grep -F -- '--operation Read' | grep -Fq -- '--topic user.profile.events'
grep -F 'User:social-service ' "$work/calls" | grep -F -- '--operation Read' | grep -Fq -- '--group social-service-profile'
echo "PASS default apply excludes Community and retains Social profile access"

# Test-only extension, assembled inside the disposable check directory.
jq '
  .principals["community-service"] = "User:community-service" |
  (.topics[] | select(.name == "user.profile.events").consumers) +=
    [{principal:"community-service", group:"community-profile-v1"}] |
  .topics += [("space", "membership", "policy") |
    {name:("community." + . + ".events"), producers:["community-service"], consumers:[]}]
' config/kafka/acls.json >"$work/isolated.json"
export KAFKA_ACLS_FILE="$work/isolated.json"
plan=$(bash scripts/kafka-acls.sh --plan)
diff -u <(echo "$default_plan") <(grep -v 'User:community-service' <<<"$plan")
acl_rows=$(awk -F'\t' '$1 == "ACL"' <<<"$plan")
consumer_rows=$(awk -F'\t' '$1 == "CONSUMER"' <<<"$plan")
replay_rows=$(awk -F'\t' '$1 == "REPLAY"' <<<"$plan")
grep -q . <<<"$replay_rows" || { echo 'FAIL no replayable DLT declared' >&2; exit 1; }
has_acl() { # PRINCIPAL FLAG NAME OPERATION
  awk -F'\t' -v p="$1" -v f="$2" -v n="$3" -v o="$4" '$2 == p && $3 == f && $4 == n && $5 == o { found = 1 } END { exit !found }' <<<"$acl_rows"
}

# The ACL declaration and the topic contract must agree before anything is checked against them:
# every contract producer, consumer, group and DLT has its ACL, every ACL topic is a contract
# topic, and every replayable DLT belongs to the same source topic in both.
contract=$(jq -er '
  def topic_name: .name // ($ENV[.nameEnv] // error("unset " + .nameEnv));
  ([.deadLetters[] | {key: .id, value: (.name // ($ENV[.nameEnv] // error("unset " + .nameEnv)))}] | from_entries) as $dlts |
  ((.topics[], (.plannedTopics[] | select(.producer))) | select(.status != "smoke-only") | topic_name as $t |
    ["TOPIC", $t],
    ["ACL", "User:" + .producer, "--topic", $t, "Write"],
    (.consumers[] |
      ["CONSUMER", "User:" + .service, $t, (.group // (($ENV[.groupEnv] // error("unset " + .groupEnv)) + (.groupSuffix // "")))],
      (select(has("deadLetter")) | ["ACL", "User:" + .service, "--topic", $dlts[.deadLetter], "Write"]))),
  ((.topics[], .plannedTopics[]) | select(.status != "smoke-only") | ["KNOWN", topic_name]),
  (.deadLetters[] | select(.name) | ["DLT", .name]) | @tsv
' config/kafka/topic-contracts.json)
contract_failures=0
while IFS=$'\t' read -r kind a b c d; do
  case $kind in
    ACL) has_acl "$a" "$b" "$c" "$d" || { echo "FAIL contract: no $d ACL for $a on $c" >&2; contract_failures=1; } ;;
    CONSUMER) grep -Fxq "CONSUMER"$'\t'"$a"$'\t'"$b"$'\t'"$c" <<<"$consumer_rows" ||
      { echo "FAIL contract: consumer $a $b $c not declared" >&2; contract_failures=1; } ;;
  esac
done <<<"$contract"
known=$(awk -F'\t' '$1 == "KNOWN" || $1 == "DLT" { print $2 }' <<<"$contract"; echo "$NOTIFICATION_DLT_TOPIC"; echo "$USER_PROFILE_DEAD_LETTER_TOPIC")
while read -r t; do
  grep -Fxq -- "$t" <<<"$known" || { echo "FAIL contract: ACL topic $t is not in the topic contract" >&2; contract_failures=1; }
done < <(awk -F'\t' '$3 == "--topic" { print $4 }' <<<"$acl_rows" | sort -u)
while IFS=$'\t' read -r _ d s; do
  got=$(jq -er --arg d "$d" '([.deadLetters[] | select(.name == $d) | .id] | first) as $id |
    [.topics[] | select(any(.consumers[]?; .deadLetter == $id)) | .name] | join(",")' config/kafka/topic-contracts.json)
  [[ $got == "$s" ]] || { echo "FAIL contract: replay $d -> $s, contract says $got" >&2; contract_failures=1; }
done <<<"$replay_rows"
(( contract_failures == 0 )) || exit 1
# A new event type requires a fresh compaction review. Check the complete
# community grant set so a stray group, DLT or additional operation fails.
jq -e '
  [.plannedTopics[] | select(.name == "user.profile.events")] as $profiles |
  ($profiles | length) == 1 and
  ($profiles[0] | .producer == "user-service" and .key == "userId" and
    .config["cleanup.policy"] == "compact" and
    (.eventTypes | sort) == ["user.profile.created.v1", "user.profile.updated.v1"] and
    (.consumers | sort_by(.service)) == [
      {service:"community-service", group:"community-profile-v1"},
      {service:"social-service", group:"social-service-profile"}]) and
  ([.plannedTopics[] | select(.producer == "community-service") | .name] | sort) ==
    ["community.membership.events", "community.policy.events", "community.space.events"]
' config/kafka/topic-contracts.json >/dev/null || { echo "FAIL C2 topic contracts" >&2; exit 1; }

# D-V41-132: badge/title definition-exposure events share the award topics and keep the
# award-level envelope while distinguishing definition-ID subject and partitionkey.
jq -e '
  def award_topic($name; $required; $exposure; $source; $dataschema; $award_subject; $def_subject; $def_key):
    [.topics[] | select(.name == $name)] as $matched |
    ($matched | length) == 1 and
    ($matched[0] |
      (.eventTypes | length) == (.eventTypes | unique | length) and
      all($required[]; . as $t | ($matched[0].eventTypes | index($t)) != null) and
      .envelope.source == $source and
      .envelope.dataschema == $dataschema and
      .envelope.subject == $award_subject and
      .envelope.partitionkey == "<awardId>" and
      .envelope.byEventType[$exposure].subject == $def_subject and
      .envelope.byEventType[$exposure].partitionkey == $def_key);
  award_topic(
    "badge.award.events";
    ["badge.award.granted.v1", "badge.award.revoked.v1", "badge.award.definition-exposure-changed.v1"];
    "badge.award.definition-exposure-changed.v1";
    "/badge-service";
    "urn:team-jegl:contracts:badge-service:event:<type>";
    "award/<awardId>";
    "badge-definition/<badgeId>";
    "<badgeId>"
  ) and
  award_topic(
    "title.award.events";
    ["title.award.granted.v1", "title.award.revoked.v1", "title.award.definition-exposure-changed.v1"];
    "title.award.definition-exposure-changed.v1";
    "/reward-service";
    "urn:team-jegl:contracts:reward-service:event:<type>";
    "title-award/<awardId>";
    "title-definition/<titleId>";
    "<titleId>"
  )
' config/kafka/topic-contracts.json >/dev/null || { echo "FAIL definition-exposure topic contracts" >&2; exit 1; }

diff -u <(
  {
    for t in community.{membership,policy,space}.events; do
      printf -- '--topic %s Describe\n--topic %s Write\n' "$t" "$t"
    done
    echo '--topic user.profile.events Read'
    echo '--topic user.profile.events Describe'
    echo '--group community-profile-v1 Read'
  } | sort
) <(awk -F'\t' '$2 == "User:community-service" {print $3, $4, $5}' <<<"$acl_rows" | sort)
echo "PASS isolated ACLs match config/kafka/topic-contracts.json"

if [[ ${1:-} == --contracts-only ]]; then exit 0; fi

# Never target a remote daemon for the disposable broker.
unset DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH
export DOCKER_HOST=unix:///var/run/docker.sock
KAFKA_CLUSTER_ID=MkU3OEVBNTcwNTJENDM2Qk KAFKA_CONFIG_DIR="$work/config" KAFKA_SECRET_DIR="$work/secrets" \
  timeout 20 docker compose --env-file .env.example -f compose.production.yaml config --format json |
  jq -e '.services.kafka.environment |
    .KAFKA_AUTHORIZER_CLASS_NAME == "org.apache.kafka.metadata.authorizer.StandardAuthorizer" and
    .KAFKA_ALLOW_EVERYONE_IF_NO_ACL_FOUND == "false" and .KAFKA_AUTO_CREATE_TOPICS_ENABLE == "false" and
    .KAFKA_LISTENER_SECURITY_PROTOCOL_MAP == "BROKER:SASL_SSL,CONTROLLER:SSL" and
    ((.KAFKA_SUPER_USERS // "") | contains("community-service") | not)' >/dev/null
echo "PASS production Compose security declaration"
image=$(timeout 20 docker compose --env-file .env.example -f compose.yaml config --format json | jq -er '.services.kafka.image')
name="kafka-acl-check-$(cat /proc/sys/kernel/random/uuid)"
cleanup() {
  status=$?
  if (( status != 0 )); then timeout 20 docker logs --tail 40 "$name" 2>&1 || true; fi
  timeout 30 docker rm -f "$name" >/dev/null 2>&1 || true
  rm -rf -- "$work"
  exit "$status"
}
trap cleanup EXIT

# An env value that is not a plain resource name (spaces, "*", "<", ">") is refused before any
# kafka-acls.sh call, so it can never become a wildcard or a split argument. A docker shim
# records every call; none may happen.
mkdir "$work/name-shim"
# shellcheck disable=SC2016 # The shim body is literal.
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/name-shim/calls"\n' "$work" >"$work/name-shim/docker"
chmod 700 "$work/name-shim/docker"
for bad in 'a<b *' '*' 'a b' "<NOTIFICATION_DLT_TOPIC>" 'x>y'; do
  for mode in --apply --remove --verify; do
    if ! NOTIFICATION_DLT_TOPIC=$bad PATH="$work/name-shim:$PATH" bash scripts/kafka-acls.sh "$mode" \
      --container none --bootstrap none:0 --command-config none >/dev/null 2>&1 && [[ ! -e $work/name-shim/calls ]]; then
      :
    else
      echo "FAIL NOTIFICATION_DLT_TOPIC='$bad' was not refused by $mode" >&2
      exit 1
    fi
  done
done
echo "PASS names that are not plain resource names are refused before any ACL call"

mapfile -t principals < <(awk -F'\t' '{ print $2 }' <<<"$acl_rows" | sort -u)
mapfile -t topics < <(awk -F'\t' '$3 == "--topic" { print $4 }' <<<"$acl_rows" | sort -u)
users=(admin replay-no-write)
for p in "${principals[@]}"; do users+=("${p#User:}"); done
declare -A password
jaas="org.apache.kafka.common.security.plain.PlainLoginModule required"
for user in "${users[@]}"; do
  password[$user]=$(openssl rand -hex 24)
  jaas+=" user_$user=\"${password[$user]}\""
done
jaas_server="$jaas username=\"admin\" password=\"${password[admin]}\";"
# The JVM options shorten the start of the many short-lived clients, which is most of this check's time.
cat >"$work/env" <<EOF
CLUSTER_ID=MkU3OEVBNTcwNTJENDM2Qk
KAFKA_NODE_ID=1
KAFKA_PROCESS_ROLES=broker,controller
KAFKA_LISTENERS=SASL://localhost:9092,CONTROLLER://localhost:9093
KAFKA_ADVERTISED_LISTENERS=SASL://localhost:9092
KAFKA_LISTENER_SECURITY_PROTOCOL_MAP=SASL:SASL_PLAINTEXT,CONTROLLER:SASL_PLAINTEXT
KAFKA_CONTROLLER_LISTENER_NAMES=CONTROLLER
KAFKA_CONTROLLER_QUORUM_VOTERS=1@localhost:9093
KAFKA_INTER_BROKER_LISTENER_NAME=SASL
KAFKA_SASL_ENABLED_MECHANISMS=PLAIN
KAFKA_SASL_MECHANISM_INTER_BROKER_PROTOCOL=PLAIN
KAFKA_SASL_MECHANISM_CONTROLLER_PROTOCOL=PLAIN
KAFKA_LISTENER_NAME_SASL_PLAIN_SASL_JAAS_CONFIG=$jaas_server
KAFKA_LISTENER_NAME_CONTROLLER_PLAIN_SASL_JAAS_CONFIG=$jaas_server
KAFKA_AUTHORIZER_CLASS_NAME=org.apache.kafka.metadata.authorizer.StandardAuthorizer
KAFKA_SUPER_USERS=User:admin
KAFKA_ALLOW_EVERYONE_IF_NO_ACL_FOUND=false
KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR=1
KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR=1
KAFKA_TRANSACTION_STATE_LOG_MIN_ISR=1
KAFKA_SHARE_COORDINATOR_STATE_TOPIC_REPLICATION_FACTOR=1
KAFKA_SHARE_COORDINATOR_STATE_TOPIC_MIN_ISR=1
KAFKA_NUM_PARTITIONS=3
KAFKA_AUTO_CREATE_TOPICS_ENABLE=false
KAFKA_JVM_PERFORMANCE_OPTS=-XX:TieredStopAtLevel=1 -XX:+UseSerialGC
EOF
timeout 120 docker run -d --name "$name" --network none --hostname localhost --env-file "$work/env" "$image" >/dev/null

for user in "${users[@]}"; do
  printf 'security.protocol=SASL_PLAINTEXT\nsasl.mechanism=PLAIN\nsasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username="%s" password="%s";\n' \
    "$user" "${password[$user]}" |
    timeout 30 docker exec -i "$name" sh -c "umask 077 && cat >/tmp/$user.properties"
done

for attempt in {1..60}; do
  kafka admin kafka-topics.sh --list >/dev/null 2>&1 && break
  (( attempt < 60 )) || { echo 'FAIL broker did not become ready' >&2; exit 1; }
  sleep 2
done
failures=0
printf '%s\n' "${topics[@]}" >"$work/topics"
job() { kafka admin kafka-topics.sh --create --topic "$1" --partitions 3 --replication-factor 1; }
run_parallel "$work/topics" 'topic creation'
if (( failures )) || grep -vqx 0 "$work"/done/*; then
  cat "$work"/out/*
  echo 'FAIL topics were not created' >&2
  exit 1
fi
# Nothing else runs while ACLs are applied or removed, so those calls may use every slot.
acls() { KAFKA_ACLS_PARALLEL=$parallel bash scripts/kafka-acls.sh "$@" --container "$name" --bootstrap localhost:9092 --command-config /tmp/admin.properties; }
# Query the running broker. Never print the config dump (it may include JAAS settings).
broker_config=$(kafka admin kafka-configs.sh --describe --entity-type brokers --entity-name 1 --all)
for setting in authorizer.class.name=org.apache.kafka.metadata.authorizer.StandardAuthorizer \
    auto.create.topics.enable=false sasl.enabled.mechanisms=PLAIN; do
  awk -v expected="$setting" '$1 == expected {found=1} END {exit !found}' <<<"$broker_config" ||
    { echo "FAIL effective broker setting $setting" >&2; exit 1; }
done
unset broker_config
# With no ACL on this resource, a denial also checks default-deny and no superuser bypass.
status=0
denial=$(kafka community-service kafka-console-consumer.sh --topic user.profile.events \
  --partition 0 --offset earliest --timeout-ms 10000 --max-messages 1 2>&1) || status=$?
if (( status > 1 )) || ! grep -Eq 'TopicAuthorizationException|[Nn]ot authorized|[Aa]uthorization failed' <<<"$denial"; then
  echo "FAIL Community was not explicitly denied before ACL application: $(end_reason "$status")" >&2
  exit 1
fi
echo "PASS effective broker security and pre-grant Community denial"
acls --apply >/dev/null

uuid() { cat /proc/sys/kernel/random/uuid; }

if out=$(acls --verify) && grep -q '^VERIFIED' <<<"$out"; then
  pass "broker ACLs equal the declaration ($(wc -l <<<"$acl_rows") ACLs, ${#topics[@]} topics)"
else
  fail "verify after apply: $out"
fi

# The same broker must fail default verification for exactly the nine test grants.
if out=$(KAFKA_ACLS_FILE='' acls --verify 2>&1); then
  fail "default verify accepted Community ACLs"
elif [[ $(grep -c '^EXTRA ' <<<"$out") == 9 && $(grep -c '^EXTRA .*User:community-service' <<<"$out") == 9 ]] &&
  ! grep -q '^MISSING ' <<<"$out"; then
  pass "default verify flags all nine Community ACLs as extra and misses none"
else
  fail "unexpected default verify result: $out"
fi

first_without() { # FLAG NAME OPERATION [PREFER_OPERATION]: first principal without OPERATION, preferring one with PREFER_OPERATION
  local p
  if [[ -n ${4:-} ]]; then
    for p in "${principals[@]}"; do
      has_acl "$p" "$1" "$2" "$3" || ! has_acl "$p" "$1" "$2" "$4" || { echo "$p"; return; }
    done
  fi
  for p in "${principals[@]}"; do has_acl "$p" "$1" "$2" "$3" || { echo "$p"; return; }; done
}

echo "CASE write permissions on every topic"
declared_checks "$KAFKA_ACLS_FILE" >"$work/declared"
: >"$work/ran-write"
: >"$work/ran-read"
: >"$work/ran-replay"
# One allowed write per writer and one denied write per topic: a reader of the topic when there is one.
: >"$work/writes"
mkdir "$work/records"
for t in "${topics[@]}"; do
  while IFS= read -r p; do
    key=$(uuid)
    record="$key"$'\t'"{\"type\":\"acl-check\",\"id\":\"$key\"}"
    printf '%s\n' "$record" >>"$work/records/$t"
    printf 'allow\t%s\t%s\t%s\n' "${p#User:}" "$t" "$record" >>"$work/writes"
  done < <(awk -F'\t' -v t="$t" '$3 == "--topic" && $4 == t && $5 == "Write" { print $2 }' <<<"$acl_rows")
  denied=$(first_without --topic "$t" Write Read)
  printf 'deny\t%s\t%s\t%s\n' "${denied#User:}" "$t" "$(uuid)"$'\t''{"type":"denied"}' >>"$work/writes"
done
job() {
  local want user t key value
  IFS=$'\t' read -r want user t key value <<<"$1"
  printf '%s\t%s\t%s\n' "$want" "$user" "$t"
  produce "$user" "$t" "$key"$'\t'"$value"
}
run_parallel "$work/writes" 'write checks'
for out in "$work"/out/*; do
  IFS=$'\t' read -r want user t <"$out"
  status=$(<"$work/done/${out##*/}")
  printf 'write\t%s\t%s\t%s\n' "$want" "$user" "$t" >>"$work/ran-write"
  if ! write_verdict "$want" "$status" "$(<"$out")"; then
    fail "$user $want write $t: $(end_reason "$status"), $(first_exception "$(<"$out")")"
  elif [[ $want == allow ]]; then
    pass "$user may write $t"
  else
    pass "$user is denied write on $t"
  fi
done
all_declared_ran write "$work/ran-write"
# End offsets of every topic in one call: each topic holds exactly its allowed writes.
kafka admin kafka-get-offsets.sh --time -1 --exclude-internal-topics >"$work/offsets"
for t in "${topics[@]}"; do
  want=$(wc -l <"$work/records/$t")
  got=$(awk -F: -v t="$t" '$1 == t { s += $3 } END { print s + 0 }' "$work/offsets")
  if (( got == want )); then pass "$t holds only the $want allowed writes"; else fail "$t holds $got records, expected $want"; fi
done

echo "CASE read permissions of every consumer group"
# Allowed reads of one group run one after another; denied reads use a principal that may not
# read the topic, and each consumer principal is denied an undeclared group.
: >"$work/reads"
while read -r group; do
  printf 'allow-group\t%s\n' "$group" >>"$work/reads"
done < <(awk -F'\t' '{ print $4 }' <<<"$consumer_rows" | sort -u)
while IFS=$'\t' read -r _ p t g; do
  denied=$(first_without --topic "$t" Read)
  printf 'deny\t%s\t%s\t%s\n' "${denied#User:}" "$t" "$g" >>"$work/reads"
done <<<"$consumer_rows"
while IFS=$'\t' read -r p t; do
  printf 'deny\t%s\t%s\t%s\n' "${p#User:}" "$t" acl-check-undeclared-group >>"$work/reads"
done < <(awk -F'\t' '!seen[$2]++ { print $2 "\t" $3 }' <<<"$consumer_rows")
# Every read is one result file: a header with the client's status, written when the client has ended.
read_job() { # allow|deny USER TOPIC GROUP
  local file status=0
  file=$(mktemp "$work/results/XXXXXXXX.out")
  consume "$2" "$3" "$4" >"$file" || status=$?
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$status" >"${file%.out}.end"
}
job() {
  local kind a t g p
  IFS=$'\t' read -r kind a t g <<<"$1"
  if [[ $kind == allow-group ]]; then
    while IFS=$'\t' read -r _ p t _ <&4; do
      read_job allow "${p#User:}" "$t" "$a"
    done 4< <(awk -F'\t' -v g="$a" '$4 == g' <<<"$consumer_rows")
  else
    read_job deny "$a" "$t" "$g"
  fi
}
mkdir "$work/results"
run_parallel "$work/reads" 'read jobs (allowed reads of one group are one job)'
finished=0
for end in "$work"/results/*.end; do
  IFS=$'\t' read -r want user t g status <"$end"
  output=$(<"${end%.end}.out")
  finished=$((finished + 1))
  printf 'read\t%s\t%s\t%s\t%s\n' "$want" "$user" "$t" "$g" >>"$work/ran-read"
  if ! read_verdict "$want" "$status" "$output" "$t"; then
    fail "$user $want read $t as $g: $(end_reason "$status"), $(first_exception "$output")"
  elif [[ $want == allow ]]; then
    pass "$user may read $t as $g"
  else
    pass "$user is denied read on $t as $g"
  fi
done
# One allowed read per declared consumer, plus every denied read of the list.
finished_all 'read checks' "$(($(wc -l <<<"$consumer_rows") + $(grep -c '^deny' "$work/reads")))" "$finished"
all_declared_ran read "$work/ran-read"

echo "CASE dry run of every replayable DLT as ops-dlt-replay"
replay() { # [--dlt TOPIC] [--execute] as ops-dlt-replay; default DLT is $dlt
  bash scripts/kafka-dlt-replay.sh --container "$name" --bootstrap localhost:9092 \
    --command-config /tmp/ops-dlt-replay.properties --dlt "$dlt" "$@"
}
awk -F'\t' '{ print $2 "\t" $3 }' <<<"$replay_rows" >"$work/replays"
job() {
  local d s
  IFS=$'\t' read -r d s <<<"$1"
  printf '%s\t%s\n' "$d" "$s"
  replay --dlt "$d"
}
run_parallel "$work/replays" 'DLT dry runs'
for out in "$work"/out/*; do
  IFS=$'\t' read -r d s <"$out"
  want=$(wc -l <"$work/records/$d")
  status=$(<"$work/done/${out##*/}")
  printf 'replay\tallow\tops-dlt-replay\t%s\t%s\n' "$d" "$s" >>"$work/ran-replay"
  if (( status == 0 )) && grep -q "^DRY-RUN $d -> $s pending=$want " "$out"; then
    pass "ops-dlt-replay lists $want pending record(s) of $d for $s"
  else
    fail "dry run of $d: $(end_reason "$status"), $(grep -m1 -E 'DRY-RUN|Exception|Error' "$out" || echo 'no output')"
  fi
done

all_declared_ran replay "$work/ran-replay"

other="$(uuid)"$'\t''{"type":"denied"}'

# The groups of checks below run at the same time, each with one client at a time, so together they use
# at most as many slots as there are groups. They share no topic, so none can move an offset another
# compares. The three replay groups share the consumer group ops-dlt-replay, whose offsets are per topic.
#   dlt_replay_checks:   title.award.events and its User DLT
#   send_failure_checks: badge.award.events and its User DLT
#   null_value_checks:   reward.level.events and its User DLT
#   activity_checks:     activity.record.events, content.catalog.events, challenge.participation.events,
#                        groups activity-content-reference and social-service-profile
# Each runs in its own subshell with its own failure count and returns non-zero on any failure.
dlt_replay_checks() {
  failures=0
  echo 'CASE replay of a DLT with pending records in several partitions'
  # The write checks left records in the title DLT. Add twelve keys, which spread over the three
  # partitions, and send all of it back. The replay case below then starts empty.
  many=$(for _ in {1..12}; do printf '%s\t{"type":"acl-check"}\n' "$(uuid)"; done)
  produce user-service "$dlt" "$many" >/dev/null
  want=$(total "$dlt")
  before=$(total "$topic")
  out=$(replay --execute)
  after=$(total "$topic")
  spread=$(grep -c '^PARTITION .* offsets=' <<<"$out" || true)
  if (( want >= 13 && spread >= 2 && after == before + want )) && grep -q " records=$want " <<<"$out" &&
    [[ $(grep -c '^PARTITION ' <<<"$out") == 3 ]]; then
    pass "replay sent all $want records from $spread partitions with pending records"
  else
    fail "replay of several partitions ($want pending, source offsets $before -> $after): $out"
  fi

  echo "CASE DLT replay with scripts/kafka-dlt-replay.sh"
  award=$(uuid)
  record="$award"$'\t'"{\"type\":\"title.award.granted.v1\",\"subject\":\"title-award/$award\",\"data\":{\"awardId\":\"$award\"}}"
  expect_write allow reward-service "$topic" "$record"
  expect_write allow user-service "$dlt" "$record"
  before=$(total "$topic")
  if dry=$(replay) && grep -q "keys=$award" <<<"$dry" && grep -q 'pending=1 ' <<<"$dry" &&
    (( $(total "$topic") == before )); then
    pass 'dry run lists the dead letter and sends nothing'
  else
    fail "dry run: $dry"
  fi
  if out=$(replay --execute) && grep -q 'records=1 ' <<<"$out" && (( $(total "$topic") == before + 1 )); then
    pass "replay sent 1 record to $topic"
  else
    fail "replay: ${out:-}"
  fi
  # The replayed copy keeps key and value: two identical records on the same partition.
  count=$(total "$topic")
  status=0
  copies=$(kafka admin kafka-console-consumer.sh --topic "$topic" --from-beginning --max-messages "$count" \
    --timeout-ms 20000 --formatter-property print.key=true --formatter-property key.separator=$'\t' \
    --formatter-property print.partition=true 2>/dev/null) || status=$?
  copies=$(grep -F -- "$record" <<<"$copies" || true)
  if (( status == 0 )) && (( $(grep -c . <<<"$copies") == 2 )) && (( $(cut -f1 <<<"$copies" | sort -u | wc -l) == 1 )); then
    pass 'replayed record has the original key, value and partition'
  else
    fail "replayed record differs from the original: $(end_reason "$status")"
  fi
  if out=$(replay --execute) && grep -q 'records=0 ' <<<"$out" && (( $(total "$topic") == before + 1 )); then
    pass 'second replay sends nothing (offsets committed)'
  else
    fail "second replay: ${out:-}"
  fi
  expect_write deny ops-dlt-replay "$dlt" "$other"
  before=$(total "$topic")
  # Without Describe the topic is invisible to the offsets tool, or the broker names the refusal.
  if refused 'Could not match any topic-partitions|AuthorizationException' \
    bash scripts/kafka-dlt-replay.sh --container "$name" --bootstrap localhost:9092 \
    --command-config /tmp/notification-service.properties --dlt "$dlt" --execute &&
    (( $(total "$topic") == before )); then
    pass 'replay by another service principal fails and sends nothing'
  else
    fail 'replay by another service principal was not refused'
  fi
  (( failures == 0 ))
}
send_failure_checks() {
  failures=0
  local topic=badge.award.events dlt=badge.award.events.user-service.dlt
  echo 'CASE replay send failures leave the DLT offsets uncommitted'
  pending() { # number of records the replay group still has to send
    local listed
    listed=$(replay) || return
    sed -nE 's/^DRY-RUN .* pending=([0-9]+) .*/\1/p' <<<"$listed"
  }
  # Send what the write checks left in this DLT. The case then starts empty and with recorded offsets:
  # replay-no-write sees only this DLT, and a group without any visible offset is refused before sending.
  replay --execute >/dev/null
  second=$(uuid)
  second_record="$second"$'\t'"{\"type\":\"title.award.granted.v1\",\"data\":{\"awardId\":\"$second\"}}"
  expect_write allow user-service "$dlt" "$second_record"
  # A docker shim that makes only the producer's docker exec fail, silently and with status 1.
  mkdir "$work/shim"
  # shellcheck disable=SC2016 # The shim body is literal.
  printf '#!/usr/bin/env bash\nfor a; do [[ $a == */kafka-console-producer.sh ]] && { cat >/dev/null; exit 1; }; done\nexec %q "$@"\n' \
    "$(command -v docker)" >"$work/shim/docker"
  chmod 700 "$work/shim/docker"
  before=$(total "$topic")
  if PATH="$work/shim:$PATH" refused 'Producer exit status 1[.]' replay --execute &&
    (( $(total "$topic") == before )) && [[ $(pending) == 1 ]]; then
    pass 'producer exit status 1 without output fails the replay and keeps the record pending'
  else
    fail 'producer exit status was ignored'
  fi
  # A principal that may read the DLT but not write the source topic: the send itself is refused.
  for acl in "--topic $dlt" "--group ops-dlt-replay"; do
    # shellcheck disable=SC2086 # acl holds a flag and a name.
    kafka admin kafka-acls.sh --add --allow-principal User:replay-no-write --operation Read $acl >/dev/null
  done
  if refused 'TopicAuthorizationException' bash scripts/kafka-dlt-replay.sh --container "$name" \
    --bootstrap localhost:9092 --command-config /tmp/replay-no-write.properties --dlt "$dlt" --execute &&
    (( $(total "$topic") == before )) && [[ $(pending) == 1 ]]; then
    pass 'refused send fails the replay and keeps the record pending'
  else
    fail 'refused send was not reported as a failure'
  fi
  if out=$(replay --execute) && grep -q ' records=1 ' <<<"$out" && (( $(total "$topic") == before + 1 )) &&
    [[ $(pending) == 0 ]]; then
    pass 'the pending record is sent once the cause is fixed'
  else
    fail "retry after failure: ${out:-}"
  fi
  (( failures == 0 ))
}
null_value_checks() {
  failures=0
  local topic=reward.level.events dlt=reward.level.events.user-service.dlt
  echo 'CASE null values are refused'
  marker="MARKER-$(uuid)"
  printf '%s\t%s\n' "$(uuid)" "$marker" |
    kafka_stdin user-service kafka-console-producer.sh --topic "$dlt" \
      --reader-property parse.key=true --reader-property key.separator=$'\t' \
      --reader-property "null.marker=$marker" --producer-property acks=all >/dev/null 2>&1
  count=$(total "$dlt")
  status=0
  null_check=$(kafka admin kafka-console-consumer.sh --topic "$dlt" --from-beginning --max-messages "$count" \
    --timeout-ms 20000 --formatter-property print.value=true --formatter-property null.literal=IS-NULL 2>/dev/null) || status=$?
  before=$(total "$topic")
  null_refusal='has a record with a null or empty key or value; nothing was sent'
  if (( status == 0 )) && grep -qx 'IS-NULL' <<<"$null_check" &&
    refused "$null_refusal" replay && refused "$null_refusal" replay --execute && (( $(total "$topic") == before )); then
    pass 'a DLT record with a null value stops the replay before anything is sent'
  else
    fail "null value was not refused (reading it back: $(end_reason "$status"))"
  fi
  (( failures == 0 ))
}
activity_checks() {
  failures=0
  echo 'CASE activity-service holds only its three grants'
  activity_record="$(uuid)"$'\t''{"type":"activity.record.created.v1"}'
  catalog_record="$(uuid)"$'\t''{"type":"content.catalog.item-registered.v2"}'
  expect_write allow activity-service activity.record.events "$activity_record"
  expect_write deny activity-service content.catalog.events "$other"
  expect_write deny activity-service challenge.participation.events "$other"
  expect_write deny challenge-service activity.record.events "$other"
  # A fresh record, so the group has one to read whatever offset the earlier read committed.
  expect_write allow content-service content.catalog.events "$catalog_record"
  printf '%s\n' "$catalog_record" >>"$work/records/content.catalog.events"
  expect_read allow activity-service content.catalog.events activity-content-reference
  # The topic is readable, so the refusal comes from the group of another service.
  expect_read deny activity-service content.catalog.events social-service-profile GroupAuthorizationException
  (( failures == 0 ))
}
check_groups=(dlt_replay_checks send_failure_checks null_value_checks activity_checks)
declare -A check_pids=()
for checks in "${check_groups[@]}"; do
  while (( $(jobs -rp | wc -l) >= parallel )); do sleep 0.2; done
  {
    SECONDS=0
    trap 'echo "TIME $SECONDS s"' EXIT
    "$checks"
  } >"$work/$checks.log" 2>&1 &
  check_pids[$checks]=$!
done
# Wait for all of them before the ACL verification and rollback below, whatever the first one returns.
for checks in "${check_groups[@]}"; do
  status=0
  wait "${check_pids[$checks]}" || status=$?
  printf 'LOG %s\n' "$checks"
  cat "$work/$checks.log"
  if (( status == 0 )); then pass "$checks finished"; else fail "$checks exited with status $status"; fi
done

echo 'CASE verify reports undeclared ACLs; remove (rollback) takes every declared ACL away'
if ! out=$(acls --verify 2>&1) && grep -q '^EXTRA .*User:replay-no-write' <<<"$out" && ! grep -q '^MISSING' <<<"$out"; then
  pass 'verify fails on ACLs that are not declared'
else
  fail "verify did not report the undeclared ACLs: $out"
fi
acls --remove >/dev/null
left=$(kafka admin kafka-acls.sh --list)
left=$(grep -c '(principal=' <<<"$left" || true)
if ! out=$(acls --verify 2>&1) && (( $(grep -c '^MISSING' <<<"$out") == $(wc -l <<<"$acl_rows") )) && (( left == 2 )); then
  pass 'remove leaves none of the declared ACLs and keeps the others'
else
  fail "remove: $left ACLs left"
fi
expect_write deny reward-service "$topic" "$other"

if (( failures )); then
  printf '%s Kafka ACL/DLT checks failed.\n' "$failures" >&2
  exit 1
fi
echo "Kafka ACLs for ${#topics[@]} topics and DLT replay passed."
