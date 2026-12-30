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
# Delivery is at least once: a run that fails after sending leaves the offsets, so the next run sends again.
# NAME is the running Kafka container; PATH is a client configuration inside it.
# Exit status: 0 done, 1 Kafka or validation failure, 2 usage.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# For ended_by_itself and end_reason; kafka is defined below for one container and configuration.
# shellcheck source=scripts/kafka-acl-check-lib.sh
. "$root/scripts/kafka-acl-check-lib.sh"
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

config=()
[[ -z $command_config ]] || config=(--command-config "$command_config")
# TOOL ARGS...: run a Kafka CLI inside the container with the client configuration. Only kafka_stdin
# passes stdin on; any other client would take the lines of the loop that calls it.
kafka() {
  local tool=$1
  shift
  timeout 90 docker exec "$container" "/opt/kafka/bin/$tool" --bootstrap-server "$bootstrap" "${config[@]}" "$@" </dev/null
}
kafka_stdin() {
  local tool=$1
  shift
  timeout 90 docker exec -i "$container" "/opt/kafka/bin/$tool" --bootstrap-server "$bootstrap" "${config[@]}" "$@"
}

work=$(umask 077 && mktemp -d)
null_token="NULL-$(cat /proc/sys/kernel/random/uuid)"
trap 'rm -rf -- "$work"' EXIT

nothing_sent() { # REASON [FILE...]: show the client output and stop
  local reason=$1
  shift
  (( $# == 0 )) || cat -- "$@" >&2
  printf '%s; nothing was sent.\n' "$reason" >&2
  exit 1
}
reset_offsets_of() { # FILE: topic:partition:offset lines of the table that --reset-offsets prints; any other line fails
  awk -v g="$group" 'NF == 0 { next }
    !header && $0 ~ /^GROUP +TOPIC +PARTITION +NEW-OFFSET *$/ { header = 1; next }
    header && NF == 4 && $1 == g { print $2 ":" $3 ":" $4; next }
    { exit 1 }' "$1"
}
partitions_of() { # LABEL FILE: sorted partitions of topic:partition:offset lines, each of $dlt and listed once
  awk -F: -v label="$1" -v t="$dlt" '
    NF != 3 || $1 != t || $2 !~ /^(0|[1-9][0-9]*)$/ || $3 !~ /^[0-9]+$/ {
      printf "Unexpected line in the %s of %s: %s\n", label, t, $0 >"/dev/stderr"; bad = 1; next }
    seen[$2]++ { printf "Partition %s is listed twice in the %s of %s\n", $2, label, t >"/dev/stderr"; bad = 1; next }
    { print $2 }
    END { exit bad }' "$2" | sort -n
}

# topic:partition:offset lines for the earliest (-2) and latest (-1) offsets.
kafka kafka-get-offsets.sh --topic "$dlt" --time -2 >"$work/earliest"
kafka kafka-get-offsets.sh --topic "$dlt" --time -1 >"$work/latest"
# The partitions of the topic as the broker describes it. kafka-get-offsets.sh leaves out a partition
# whose offset it cannot read and still exits 0. This dry run of an offset reset changes nothing, asks
# the broker for the topic description and prints one line per partition, or none if any of them fails.
# kafka-topics.sh --describe also needs DescribeConfigs, which the replay principal does not have.
kafka kafka-consumer-groups.sh --reset-offsets --group "$group" --topic "$dlt" --to-latest --dry-run \
  >"$work/described" 2>"$work/described.err" ||
  nothing_sent "Reading the partitions of $dlt: $(end_reason $?)" "$work/described" "$work/described.err"
reset_offsets_of "$work/described" >"$work/topic" ||
  nothing_sent "The broker did not describe $dlt" "$work/described" "$work/described.err"
for list in earliest latest topic; do
  partitions_of "$list offsets" "$work/$list" >"$work/$list.partitions" || nothing_sent "Bad partition list for $dlt"
done
partition_count=$(wc -l <"$work/topic.partitions")
# Kafka numbers partitions from 0 without gaps.
if (( partition_count == 0 )) || ! cmp -s "$work/topic.partitions" <(seq 0 $((partition_count - 1))); then
  nothing_sent "The broker listed an incomplete set of partitions of $dlt" "$work/described"
fi
for list in earliest latest; do
  cmp -s "$work/$list.partitions" "$work/topic.partitions" ||
    nothing_sent "$(printf 'The %s offsets of %s cover partitions [%s], the topic has [%s]' "$list" "$dlt" \
      "$(paste -sd' ' "$work/$list.partitions")" "$(paste -sd' ' "$work/topic.partitions")")"
done

# Committed offsets of the replay group. How the client ended comes first. The tool also exits 0 after
# an error, which it prints as "Error: ..."; only "the group does not exist" means a first run.
status=0
kafka kafka-consumer-groups.sh --describe --group "$group" --offsets \
  >"$work/committed" 2>"$work/committed.err" || status=$?
ended_by_itself "$status" ||
  nothing_sent "Reading the offsets of group $group: $(end_reason "$status")" "$work/committed" "$work/committed.err"
no_group="^Error: (((The c|C)onsumer group '$group' does not exist)|(Executing consumer group command failed due to org\\.apache\\.kafka\\.common\\.errors\\.GroupIdNotFoundException: (Consumer g|G)roup $group not found))\\.\$"
if [[ $(grep -c '^Error:' "$work/committed") == 1 ]] && grep -Eq "$no_group" "$work/committed"; then
  : >"$work/committed"
elif (( status != 0 )) || grep -q '^Error:' "$work/committed" ||
  ! grep -Eq '^GROUP +TOPIC +PARTITION +CURRENT-OFFSET ' "$work/committed"; then
  nothing_sent "Reading the offsets of group $group: $(end_reason "$status")" "$work/committed" "$work/committed.err"
fi

declare -A earliest committed
while IFS=: read -r _ partition offset; do earliest[$partition]=$offset; done <"$work/earliest"
while read -r g topic partition current _; do
  [[ $g == "$group" && $topic == "$dlt" && $current =~ ^[0-9]+$ ]] && committed[$partition]=$current
done <"$work/committed"

total=0
: >"$work/records"
declare -A end
while IFS=: read -r _ partition last <&3; do
  end[$partition]=$last
  start=${committed[$partition]:-${earliest[$partition]}}
  (( start < ${earliest[$partition]} )) && start=${earliest[$partition]}
  count=$((last - start))
  (( count > 0 )) || { printf 'PARTITION %s pending=0\n' "$partition"; continue; }
  kafka kafka-console-consumer.sh --topic "$dlt" --partition "$partition" --offset "$start" \
    --max-messages "$count" --timeout-ms 30000 \
    --formatter-property print.key=true --formatter-property key.separator=$'\t' \
    --formatter-property "null.literal=$null_token" \
    >"$work/part" 2>"$work/part.err" && status=0 || status=$?
  # The consumer exits 0 when it has every record and when its own --timeout-ms ends the wait; the
  # count below tells those apart. After any other end the output proves nothing, complete or not.
  (( status == 0 )) ||
    nothing_sent "Reading $dlt partition $partition: $(end_reason "$status")" "$work/part.err"
  read_count=$(wc -l <"$work/part")
  if (( read_count != count )); then
    printf 'Read %s of %s records from %s partition %s.\n' "$read_count" "$count" "$dlt" "$partition" >&2
    cat "$work/part.err" >&2
    exit 1
  fi
  # A key is required (award/revocation events use awardId; definition-exposure events use the definition ID); values are single-line JSON.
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
(( ${#end[@]} == partition_count )) ||
  nothing_sent "Read ${#end[@]} of $partition_count partitions of $dlt"

if [[ $execute != true ]]; then
  printf 'DRY-RUN %s -> %s pending=%s (add --execute to send)\n' "$dlt" "$source_topic" "$total"
  exit 0
fi
if (( total > 0 )); then
  kafka_stdin kafka-console-producer.sh --topic "$source_topic" \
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
# Record progress only after every record was acknowledged: one call for all partitions. The tool prints
# the offsets after the broker accepted them. It also exits 0 after an error, which it prints as
# "Error: ...", so the run counts only if the client succeeded and printed exactly the wanted offsets.
# The tool reads --from-file twice, so stdin goes through a temporary file inside the container.
sort "$work/latest" >"$work/wanted"
status=0
# shellcheck disable=SC2016 # Expanded by the shell in the container.
tr : , <"$work/wanted" | timeout 90 docker exec -i "$container" sh -c \
  'file=$(mktemp) && trap "rm -f \"$file\"" EXIT && cat >"$file" && "$@" --from-file "$file"' sh \
  /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server "$bootstrap" "${config[@]}" \
  --reset-offsets --group "$group" --execute >"$work/commit" 2>"$work/commit.err" || status=$?
if (( status != 0 )) || grep -q '^Error:' "$work/commit" ||
  ! reset_offsets_of "$work/commit" >"$work/recorded" || ! sort "$work/recorded" | cmp -s - "$work/wanted"; then
  cat "$work/commit" "$work/commit.err" >&2
  printf 'Recording the offsets of group %s failed: %s; wanted %s.\n' \
    "$group" "$(end_reason "$status")" "$(paste -sd' ' "$work/wanted")" >&2
  printf '%s records were already sent to %s and may be sent again by the next run.\n' "$total" "$source_topic" >&2
  exit 1
fi
printf 'REPLAYED %s -> %s records=%s group=%s\n' "$dlt" "$source_topic" "$total" "$group"
