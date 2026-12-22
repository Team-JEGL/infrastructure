#!/usr/bin/env bash
# Isolated check of config/kafka/acls.json and scripts/kafka-dlt-replay.sh for title.award.events.
# Starts a throwaway broker (the pinned image of compose.yaml) with --network none,
# SASL_PLAINTEXT/PLAIN, StandardAuthorizer and allow.everyone.if.no.acl.found=false.
# Passwords are random per run and never leave the temporary directory and the container.
# Needs docker, jq and openssl. Removes the container on exit.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
topic=title.award.events
dlt=title.award.events.user-service.dlt
group='user-service-title'
image=$(docker compose --env-file .env.example -f compose.yaml config --format json | jq -er '.services.kafka.image')
name="kafka-acl-check-$(cat /proc/sys/kernel/random/uuid)"
work=$(umask 077 && mktemp -d)
cleanup() {
  status=$?
  if (( status != 0 )); then timeout 20 docker logs --tail 40 "$name" 2>&1 || true; fi
  timeout 30 docker rm -f "$name" >/dev/null 2>&1 || true
  rm -rf -- "$work"
  exit "$status"
}
trap cleanup EXIT

# Declared names must match the contract before anything is checked against them.
jq -e --arg t "$topic" --arg d "$dlt" --arg g "$group" '
  (.deadLetters[] | select(.name == $d) | .id) as $id |
  any(.topics[]; .name == $t and any(.consumers[]; .service == "user-service" and .group == $g and .deadLetter == $id))
' config/kafka/topic-contracts.json >/dev/null || { echo "FAIL contract: $topic/$group/$dlt not declared" >&2; exit 1; }

users=(admin reward-service user-service notification-service ops-dlt-replay replay-no-write)
declare -A password
jaas="org.apache.kafka.common.security.plain.PlainLoginModule required"
for user in "${users[@]}"; do
  password[$user]=$(openssl rand -hex 24)
  jaas+=" user_$user=\"${password[$user]}\""
done
jaas_server="$jaas username=\"admin\" password=\"${password[admin]}\";"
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
EOF
timeout 120 docker run -d --name "$name" --network none --hostname localhost --env-file "$work/env" "$image" >/dev/null

for user in "${users[@]}"; do
  printf 'security.protocol=SASL_PLAINTEXT\nsasl.mechanism=PLAIN\nsasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username="%s" password="%s";\n' \
    "$user" "${password[$user]}" |
    timeout 30 docker exec -i "$name" sh -c "umask 077 && cat >/tmp/$user.properties"
done

kafka() { # USER TOOL ARGS...
  local user=$1 tool=$2
  shift 2
  timeout 90 docker exec -i "$name" "/opt/kafka/bin/$tool" --bootstrap-server localhost:9092 \
    --command-config "/tmp/$user.properties" "$@"
}
for attempt in {1..60}; do
  kafka admin kafka-topics.sh --list >/dev/null 2>&1 && break
  (( attempt < 60 )) || { echo 'FAIL broker did not become ready' >&2; exit 1; }
  sleep 2
done
for t in "$topic" "$dlt"; do
  kafka admin kafka-topics.sh --create --topic "$t" --partitions 3 --replication-factor 1 >/dev/null
done
bash scripts/kafka-acls.sh --apply --container "$name" --bootstrap localhost:9092 --command-config /tmp/admin.properties

failures=0
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
total() { # TOPIC: sum of end offsets, read as admin
  kafka admin kafka-get-offsets.sh --topic "$1" --time -1 | awk -F: '{ s += $3 } END { print s + 0 }'
}
produce() { # USER TOPIC RECORD(key<TAB>value): prints the client output
  printf '%s\n' "$3" | kafka "$1" kafka-console-producer.sh --topic "$2" \
    --reader-property parse.key=true --reader-property key.separator=$'\t' \
    --producer-property acks=all --producer-property max.block.ms=10000 \
    --producer-property delivery.timeout.ms=15000 --producer-property request.timeout.ms=10000 2>&1 || true
}
expect_write() { # allow|deny USER TOPIC RECORD
  local want=$1 user=$2 t=$3 before after output
  before=$(total "$t")
  output=$(produce "$user" "$t" "$4")
  after=$(total "$t")
  if [[ $want == allow ]] && (( after == before + 1 )) && ! grep -q 'Exception' <<<"$output"; then
    pass "$user may write $t"
  elif [[ $want == deny ]] && (( after == before )) && grep -q 'TopicAuthorizationException' <<<"$output"; then
    pass "$user is denied write on $t"
  else
    fail "$user $want write $t (offsets $before -> $after): $(grep -m1 -o '[A-Za-z]*Exception[^ ]*' <<<"$output" || true)"
  fi
}
consume() { # USER TOPIC GROUP: first record as key<TAB>value plus client output
  kafka "$1" kafka-console-consumer.sh --topic "$2" --group "$3" --from-beginning \
    --max-messages 1 --timeout-ms 20000 \
    --formatter-property print.key=true --formatter-property key.separator=$'\t' 2>&1 || true
}
expect_read() { # allow|deny USER TOPIC GROUP EXPECTED_RECORD
  local output
  output=$(consume "$2" "$3" "$4")
  if [[ $1 == allow ]] && grep -Fxq -- "$5" <<<"$output"; then
    pass "$2 may read $3 as $4"
  elif [[ $1 == deny ]] && ! grep -Fxq -- "$5" <<<"$output" &&
    grep -Eq '(Topic|Group)AuthorizationException' <<<"$output"; then
    pass "$2 is denied read on $3 as $4"
  else
    fail "$2 $1 read $3 as $4: $(grep -m1 -o '[A-Za-z]*Exception[^ ]*' <<<"$output" || echo 'record mismatch')"
  fi
}

award=$(cat /proc/sys/kernel/random/uuid)
record="$award"$'\t'"{\"type\":\"title.award.granted.v1\",\"subject\":\"title-award/$award\",\"data\":{\"awardId\":\"$award\"}}"
other="$(cat /proc/sys/kernel/random/uuid)"$'\t''{"type":"denied"}'

echo "CASE write permissions on $topic and $dlt"
expect_write allow reward-service "$topic" "$record"
expect_write deny user-service "$topic" "$other"
expect_write deny notification-service "$topic" "$other"
expect_write allow user-service "$dlt" "$record"
expect_write deny reward-service "$dlt" "$other"
expect_write deny notification-service "$dlt" "$other"

echo "CASE read permissions"
expect_read allow user-service "$topic" "$group" "$record"
expect_read deny notification-service "$topic" "$group" "$record"
expect_read deny user-service "$topic" user-service-badge "$record"
expect_read deny reward-service "$dlt" ops-dlt-replay "$record"

echo "CASE DLT replay with scripts/kafka-dlt-replay.sh"
replay() {
  bash scripts/kafka-dlt-replay.sh --container "$name" --bootstrap localhost:9092 \
    --command-config /tmp/ops-dlt-replay.properties --dlt "$dlt" "$@"
}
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
copies=$(kafka admin kafka-console-consumer.sh --topic "$topic" --from-beginning --max-messages 2 --timeout-ms 20000 \
  --formatter-property print.key=true --formatter-property key.separator=$'\t' \
  --formatter-property print.partition=true 2>/dev/null || true)
if (( $(grep -Fc -- "$record" <<<"$copies") == 2 )) && (( $(cut -f1 <<<"$copies" | sort -u | wc -l) == 1 )); then
  pass 'replayed record has the original key, value and partition'
else
  fail 'replayed record differs from the original'
fi
if out=$(replay --execute) && grep -q 'records=0 ' <<<"$out" && (( $(total "$topic") == before + 1 )); then
  pass 'second replay sends nothing (offsets committed)'
else
  fail "second replay: ${out:-}"
fi
expect_write deny ops-dlt-replay "$dlt" "$other"
before=$(total "$topic")
if ! bash scripts/kafka-dlt-replay.sh --container "$name" --bootstrap localhost:9092 \
  --command-config /tmp/notification-service.properties --dlt "$dlt" --execute >/dev/null 2>&1 &&
  (( $(total "$topic") == before )); then
  pass 'replay by another service principal fails and sends nothing'
else
  fail 'replay by another service principal was not refused'
fi

echo 'CASE replay send failures leave the DLT offsets uncommitted'
pending() { # number of records the replay group still has to send
  replay | sed -nE 's/^DRY-RUN .* pending=([0-9]+) .*/\1/p'
}
second="$(cat /proc/sys/kernel/random/uuid)"
second_record="$second"$'\t'"{\"type\":\"title.award.granted.v1\",\"data\":{\"awardId\":\"$second\"}}"
expect_write allow user-service "$dlt" "$second_record"
# A docker shim that makes only the producer's docker exec fail, silently and with status 1.
mkdir "$work/shim"
# shellcheck disable=SC2016 # The shim body is literal.
printf '#!/usr/bin/env bash\nfor a; do [[ $a == */kafka-console-producer.sh ]] && { cat >/dev/null; exit 1; }; done\nexec %q "$@"\n' \
  "$(command -v docker)" >"$work/shim/docker"
chmod 700 "$work/shim/docker"
before=$(total "$topic")
if ! PATH="$work/shim:$PATH" replay --execute >/dev/null 2>&1 &&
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
if ! bash scripts/kafka-dlt-replay.sh --container "$name" --bootstrap localhost:9092 \
  --command-config /tmp/replay-no-write.properties --dlt "$dlt" --execute >/dev/null 2>&1 &&
  (( $(total "$topic") == before )) && [[ $(pending) == 1 ]]; then
  pass 'refused send fails the replay and keeps the record pending'
else
  fail 'refused send was not reported as a failure'
fi
if out=$(replay --execute) && grep -q 'records=1 ' <<<"$out" && (( $(total "$topic") == before + 1 )) &&
  [[ $(pending) == 0 ]]; then
  pass 'the pending record is sent once the cause is fixed'
else
  fail "retry after failure: ${out:-}"
fi

echo 'CASE null values are refused'
marker="MARKER-$(cat /proc/sys/kernel/random/uuid)"
printf '%s\t%s\n' "$(cat /proc/sys/kernel/random/uuid)" "$marker" |
  kafka user-service kafka-console-producer.sh --topic "$dlt" \
    --reader-property parse.key=true --reader-property key.separator=$'\t' \
    --reader-property "null.marker=$marker" --producer-property acks=all >/dev/null 2>&1
null_check=$(kafka admin kafka-console-consumer.sh --topic "$dlt" --from-beginning --max-messages 3 --timeout-ms 20000 \
  --formatter-property print.value=true --formatter-property null.literal=IS-NULL 2>/dev/null || true)
before=$(total "$topic")
if grep -qx 'IS-NULL' <<<"$null_check" &&
  ! replay >/dev/null 2>&1 && ! replay --execute >/dev/null 2>&1 && (( $(total "$topic") == before )); then
  pass 'a DLT record with a null value stops the replay before anything is sent'
else
  fail 'null value was not refused'
fi

if (( failures )); then
  printf '%s Kafka ACL/DLT checks failed.\n' "$failures" >&2
  exit 1
fi
echo 'Kafka ACLs for title.award.events and DLT replay passed.'
