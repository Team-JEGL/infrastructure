#!/usr/bin/env bash
# Creates the first-release topics, applies the ACLs and verifies both. Safe to run again.
# Usage: launch-kafka.sh CONTAINER ADMIN_CONFIG
# ADMIN_CONFIG is an administrator client configuration path inside the Kafka container.
set -euo pipefail
container=${1:?Supply the Kafka container} config=${2:?Supply the admin client configuration path}
cd "$(dirname "${BASH_SOURCE[0]}")/.."
set -a
# shellcheck source=config/launch/kafka.env
source config/launch/kafka.env
set +a
export KAFKA_ACLS_FILE=config/launch/kafka-acls.json
bootstrap=kafka:29092
topics() {
  timeout 60 docker exec -e KAFKA_HEAP_OPTS=-Xmx128m "$container" /opt/kafka/bin/kafka-topics.sh \
    --bootstrap-server "$bootstrap" --command-config "$config" "$@"
}
policy() { if [[ $1 == user.profile.events ]]; then echo compact; else echo delete; fi; }

plan=$(bash scripts/kafka-acls.sh --plan)
mapfile -t names < <(awk -F'\t' '$1 == "ACL" && $3 == "--topic" { print $4 }' <<<"$plan" | sort -u)
[[ ${#names[@]} == 11 ]] || { echo "Expected 7 topics and 4 dead letter topics, got ${#names[@]}" >&2; exit 1; }
if [[ ${3:-} != --verify-only ]]; then
for topic in "${names[@]}"; do
  topics --create --if-not-exists --topic "$topic" --partitions 3 --replication-factor 1 \
    --config "cleanup.policy=$(policy "$topic")"
done
fi
described=$(topics --describe)
for topic in "${names[@]}"; do
  # An existing topic keeps its old settings, so compare what the broker reports.
  awk -F'\t' -v topic="$topic" -v policy="$(policy "$topic")" '
    $1 == "Topic: " topic && /PartitionCount: 3\t/ && /ReplicationFactor: 1\t/ && $0 ~ ("[ ,\t]cleanup[.]policy=" policy "($|,[^,=]+=)") { found = 1 }
    END { exit !found }' <<<"$described" ||
    { echo "Topic $topic does not have 3 partitions and cleanup.policy=$(policy "$topic")" >&2; exit 1; }
done
echo "Topics ready: ${#names[@]}"
options=(--container "$container" --bootstrap "$bootstrap" --command-config "$config")
if [[ ${3:-} != --verify-only ]]; then bash scripts/kafka-acls.sh --apply "${options[@]}" >/dev/null; fi
bash scripts/kafka-acls.sh --verify "${options[@]}"
