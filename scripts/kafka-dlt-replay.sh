#!/usr/bin/env bash
# Sends dead letters back to the source topic declared in config/kafka/topic-contracts.json.
#
#   scripts/kafka-dlt-replay.sh --container NAME --bootstrap HOST:PORT --dlt TOPIC \
#     [--command-config PATH] [--execute]
#
# Without --execute it only lists, per partition, the pending offset range and the keys.
# With --execute it copies the pending records (key and value; DLT headers are dropped)
# to the source topic with acks=all and then commits the DLT end offsets of the
# consumer group "ops-dlt-replay", so a second run does not send them again.
# Pending = from the group's committed offset (or the earliest offset) up to the
# end offset read at the start of the run. Records that arrive later wait for the next run.
# NAME is the running Kafka container; PATH is a client configuration inside it.
# Exit status: 0 done, 1 Kafka or validation failure, 2 usage.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
contracts=${KAFKA_TOPIC_CONTRACTS:-$root/config/kafka/topic-contracts.json}
group=ops-dlt-replay
container='' bootstrap='' command_config='' dlt='' execute=false
usage() { sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
while (( $# )); do
  case $1 in
    --container) container=${2:?}; shift 2 ;;
    --bootstrap) bootstrap=${2:?}; shift 2 ;;
    --command-config) command_config=${2:?}; shift 2 ;;
    --dlt) dlt=${2:?}; shift 2 ;;
    --execute) execute=true; shift ;;
    *) usage ;;
  esac
done
[[ -n $container && -n $bootstrap && -n $dlt ]] || usage

# The source topic is the one whose consumer declares this DLT. Exactly one is required.
source_topic=$(jq -er --arg dlt "$dlt" '
  [.deadLetters[] | select(.name == $dlt) | .id] as $ids |
  if ($ids | length) != 1 then error("DLT is not declared by name: " + $dlt) else . end |
  [.topics[] | select(any(.consumers[]?; .deadLetter == $ids[0])) | .name // empty] |
  if length != 1 then error("DLT must belong to exactly one named source topic: " + $dlt) else .[0] end
' "$contracts")
[[ $source_topic != "$dlt" ]] || { echo 'DLT and source topic must differ.' >&2; exit 1; }

kafka() { # TOOL ARGS...: run a Kafka CLI inside the container with the client configuration
  local tool=$1
  shift
  local -a config=()
  [[ -z $command_config ]] || config=(--command-config "$command_config")
  # Only the producer reads stdin. Any other client would take the lines of the loop that calls it.
  if [[ $tool == kafka-console-producer.sh ]]; then
    timeout 90 docker exec -i "$container" "/opt/kafka/bin/$tool" --bootstrap-server "$bootstrap" "${config[@]}" "$@"
  else
    timeout 90 docker exec "$container" "/opt/kafka/bin/$tool" --bootstrap-server "$bootstrap" "${config[@]}" "$@" </dev/null
  fi
}

work=$(umask 077 && mktemp -d)
null_token="NULL-$(cat /proc/sys/kernel/random/uuid)"
trap 'rm -rf -- "$work"' EXIT

# topic:partition:offset lines for the earliest (-2) and latest (-1) offsets.
kafka kafka-get-offsets.sh --topic "$dlt" --time -2 >"$work/earliest"
kafka kafka-get-offsets.sh --topic "$dlt" --time -1 >"$work/latest"
# Committed offsets of the replay group; a group that has never committed has none.
kafka kafka-consumer-groups.sh --describe --group "$group" --offsets >"$work/committed" 2>"$work/committed.err" || {
  grep -q 'does not exist' "$work/committed.err" || { cat "$work/committed.err" >&2; exit 1; }
}

declare -A earliest committed
while IFS=: read -r _ partition offset; do earliest[$partition]=$offset; done <"$work/earliest"
while read -r g topic partition current _; do
  [[ $g == "$group" && $topic == "$dlt" && $current =~ ^[0-9]+$ ]] && committed[$partition]=$current
done <"$work/committed"

total=0
: >"$work/records"
declare -A end
while IFS=: read -r _ partition last <&3; do
  [[ $partition =~ ^[0-9]+$ && $last =~ ^[0-9]+$ ]] || { echo "Unexpected offset line for $dlt" >&2; exit 1; }
  end[$partition]=$last
  start=${committed[$partition]:-${earliest[$partition]:-0}}
  (( start < ${earliest[$partition]:-0} )) && start=${earliest[$partition]}
  count=$((last - start))
  (( count > 0 )) || { printf 'PARTITION %s pending=0\n' "$partition"; continue; }
  kafka kafka-console-consumer.sh --topic "$dlt" --partition "$partition" --offset "$start" \
    --max-messages "$count" --timeout-ms 30000 \
    --formatter-property print.key=true --formatter-property key.separator=$'\t' \
    --formatter-property "null.literal=$null_token" \
    >"$work/part" 2>"$work/part.err" || true
  read_count=$(wc -l <"$work/part")
  if (( read_count != count )); then
    printf 'Read %s of %s records from %s partition %s.\n' "$read_count" "$count" "$dlt" "$partition" >&2
    cat "$work/part.err" >&2
    exit 1
  fi
  # A key is required (the consumer validates key == awardId); values are single-line JSON.
  # The formatter prints a null key or value as the per-run random token, never as "null",
  # so a null is told apart from a record whose bytes are the text "null".
  if awk -F'\t' -v nul="$null_token" \
    'NF < 2 || $1 == "" || $1 == nul || $2 == "" || $2 == nul { bad = 1 } END { exit !bad }' "$work/part"; then
    printf 'Partition %s has a record with a null or empty key or value; nothing was sent.\n' "$partition" >&2
    exit 1
  fi
  printf 'PARTITION %s offsets=%s..%s pending=%s keys=%s\n' "$partition" "$start" "$((last - 1))" "$count" \
    "$(cut -f1 "$work/part" | paste -sd, -)"
  cat "$work/part" >>"$work/records"
  total=$((total + count))
done 3<"$work/latest"
if (( ${#end[@]} == 0 || ${#end[@]} != $(wc -l <"$work/latest") )); then
  printf 'Read %s of %s partitions of %s; nothing was sent.\n' "${#end[@]}" "$(wc -l <"$work/latest")" "$dlt" >&2
  exit 1
fi

if [[ $execute != true ]]; then
  printf 'DRY-RUN %s -> %s pending=%s (add --execute to send)\n' "$dlt" "$source_topic" "$total"
  exit 0
fi
if (( total > 0 )); then
  kafka kafka-console-producer.sh --topic "$source_topic" \
    --reader-property parse.key=true --reader-property key.separator=$'\t' \
    --producer-property acks=all --producer-property max.block.ms=15000 \
    --producer-property delivery.timeout.ms=30000 --producer-property request.timeout.ms=15000 \
    <"$work/records" >"$work/produce.out" 2>&1 && produce_status=0 || produce_status=$?
  # A non-zero exit (timeout, docker exec, the producer) or a logged send error is a failure.
  if (( produce_status != 0 )) || grep -Eq 'ERROR|Exception' "$work/produce.out"; then
    cat "$work/produce.out" >&2
    printf 'Producer exit status %s.\n' "$produce_status" >&2
    printf 'Sending to %s failed; DLT offsets were not committed. Re-run after the cause is fixed (records already sent will be sent again).\n' "$source_topic" >&2
    exit 1
  fi
fi
# Record progress only after every record was acknowledged.
for partition in "${!end[@]}"; do
  kafka kafka-consumer-groups.sh --reset-offsets --group "$group" --topic "$dlt:$partition" \
    --to-offset "${end[$partition]}" --execute >/dev/null
done
printf 'REPLAYED %s -> %s records=%s group=%s\n' "$dlt" "$source_topic" "$total" "$group"
