#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted jq programs on purpose.
# Checks for the Social v2 relationship-event assertions of
# scripts/mn56-social-content-e2e.sh. No Docker and no Kafka: e2e_kafka, the
# Kafka CLI wrapper under the reader, is replaced by a mock that serves topic
# partitions from files, so the real reader (e2e_kafka_scan) runs too.
# Needs node and npm (pinned ajv from scripts/mn56-event-schema).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# shellcheck source=scripts/backend-smoke-e2e.sh
source scripts/backend-smoke-e2e.sh
# shellcheck source=scripts/mn56-social-content-e2e.sh
source scripts/mn56-social-content-e2e.sh
failures=0
check() { # NAME COMMAND...: the command must succeed
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then printf 'PASS %s\n' "$name"; else printf 'FAIL %s\n' "$name"; failures=$((failures + 1)); fi
}
# refuse NAME STATUS DIAGNOSTIC COMMAND...: the command must reject with exactly
# exit STATUS and print the expected DIAGNOSTIC (an extended regex) on stdout or
# stderr. Any other failure (a missing function: 127, a Kafka read failure: 4,
# another check firing first) is a failed check, not a rejection.
# Exit statuses: 1 validator (SCHEMA FAIL) or version mismatch, 5 jq error().
refuse() {
  local name=$1 expected=$2 diagnostic=$3 output status
  shift 3
  output=$("$@" 2>&1) && status=0 || status=$?
  if [[ $status == "$expected" ]] && grep -Eq -- "$diagnostic" <<<"$output"; then
    printf 'PASS %s\n' "$name"
  else
    printf 'FAIL %s (exit %s, expected %s with /%s/)\n' "$name" "$status" "$expected" "$diagnostic"
    failures=$((failures + 1))
  fi
}

# --- Kafka mock: $work/kafka/<partition> holds KEY|VALUE lines in offset order.
topic=social.relationship.events
e2e_kafka() {
  local p f
  case $1 in
    get-offsets)
      for f in "$work"/kafka/*; do
        p=${f##*/}
        if [[ $* == *earliest* ]]; then echo "$topic:$p:0"; else echo "$topic:$p:$(wc -l <"$f")"; fi
      done ;;
    console-consumer)
      p=$(sed -E 's/.*--partition ([0-9]+).*/\1/' <<<"$*")
      cat "$work/kafka/$p" ;;
    *) return 1 ;;
  esac
}
# topic PARTITION:KEY:EVENT_JSON ...: reset the topic and append records.
load() {
  rm -rf -- "$work/kafka"
  mkdir "$work/kafka"
  : >"$work/kafka/0"; : >"$work/kafka/1"; : >"$work/kafka/2"
  local record p rest key
  for record in "$@"; do
    p=${record%%:*} rest=${record#*:} key=${rest%%:*}
    printf '%s|%s\n' "$key" "${rest#*:}" >>"$work/kafka/$p"
  done
}

# --- Events from the vendored ai-team v2 examples, re-keyed to one relationship.
ex=config/contracts/social-service/examples
rel=01a22161-fe80-7000-8000-00000000f0aa
blk=01a22161-fe80-7000-8000-00000000b0aa
event() { # TYPE ID VERSION [JQ]
  jq -c --arg id "01a22161-fe80-7000-8000-0000000ee$2" --argjson v "$3" --arg rel "$rel" --arg blk "$blk" "
    .id = \$id | .correlationid = \$id | .data.version = \$v
    | if .data.relationshipId then .data.relationshipId = \$rel | .partitionkey = \$rel | .subject = \"relationship/\" + \$rel
      else .data.blockId = \$blk | .partitionkey = \$blk | .subject = \"block/\" + \$blk end
    | ${4:-.}" "$ex/social.relationship.$1.v2/valid-basic.json"
}
c1=$(event follow-created 001 1)
d2=$(event follow-deleted 002 2)
c3=$(event follow-created 003 3)
b1=$(event block-created 005 1)
d4=$(event follow-deleted 004 4 ".data.reason = \"BLOCKED\" | .causationid = $(jq .id <<<"$b1")")
other=$(event follow-created 0bb 1 '.partitionkey = "01a22161-fe80-7000-8000-00000000f0bb" | .data.relationshipId = .partitionkey')
versions() { mn56_sc_versions "$topic" "$rel" relationshipId '1 2 3 4'; }
created1() {
  local id
  id=$(mn56_sc_audit "$topic" "$rel" '.type == "social.relationship.follow-created.v2" and .data.version == 1') || return
  [[ $id == "${1:-}" ]]
}

# --- Reader: partition and Kafka record key in the output --------------------------
scan_columns() { [[ $(e2e_kafka_scan "$topic" true | cut -f1,2) == "0"$'\t'"$rel"$'\n'"1"$'\t'"$blk" ]]; }
records_columns() { [[ $(e2e_kafka_records "$topic" true | cut -f1) == "$rel"$'\n'"$blk" ]]; }
load "0:$rel:$c1" "1:$blk:$b1"
check 'reader prints PARTITION, KEY and VALUE' scan_columns
check 'e2e_kafka_records keeps KEY<TAB>VALUE for existing callers' records_columns

# --- [Medium 1] (partition, Kafka key) grouping ------------------------------------
load "0:$rel:$c1" "0:$blk:$b1" "0:$rel:$d2" "0:$rel:$c3" "0:$rel:$d4" "2:x:$other"
check 'one partition, versions 1 2 3 4' versions
check 'block entity has version 1' mn56_sc_versions "$topic" "$blk" blockId 1
load "0:$rel:$c1" "0:$rel:$d2" "1:$rel:$c3" "1:$rel:$d4"
spread="entity $rel appears in partitions 0,1"
refuse '[M1] 1->2 on partition 0 and 3->4 on partition 1 is not one sequence' 5 "$spread" versions
refuse '[M1] audit refuses an entity spread over two partitions' 5 "$spread" created1 "$(jq -r .id <<<"$c1")"
keys_differ="Kafka record key and payload partitionkey differ for $rel"
load "0:$rel:$c1" "0:$rel:$d2" "0:wrong-key:$c3" "0:$rel:$d4"
refuse '[M1] Kafka record key differing from partitionkey fails' 5 "$keys_differ" versions
load "0:$rel:$c1" "0:$rel:$d2" "0:$rel:$c3" "0:$rel:$(jq -c '.partitionkey = "01a22161-fe80-7000-8000-00000000f0cc"' <<<"$d4")"
refuse '[M1] payload partitionkey differing from the Kafka key fails' 5 "$keys_differ" versions
load "0:$rel:$c1" "0:$rel:$c3" "0:$rel:$d2" "0:$rel:$d4"
refuse 'offset order 1 3 2 4 fails' 1 'versions: \[1 3 2 4\], expected \[1 2 3 4\]' versions

# --- [Medium 2] one duplicate rule for the audit and the version check ---------------
id1=$(jq -r .id <<<"$c1")
load "0:$rel:$c1" "0:$rel:$d2" "0:$rel:$c1" "0:$rel:$c3" "0:$rel:$d4"
check '[M2] identical republish (same key and bytes) passes the first audit' created1 "$id1"
check '[M2] identical republish is not a new version' versions
two_copies() { [[ $(mn56_sc_copies "$topic" "$rel" "$id1") == 2 ]]; }
check 'identical copies are counted (lease republish)' two_copies
c1x=$(jq -c '.data.mutual = (.data.mutual | not)' <<<"$c1")
collision="CloudEvent $id1 published again with a different key or payload"
load "0:$rel:$c1" "0:$rel:$d2" "0:$rel:$c1x" "0:$rel:$c3" "0:$rel:$d4"
refuse '[M2] same id with different data fails the version check' 5 "$collision" versions
refuse '[M2] same id with different data fails the audit' 5 "$collision" created1 "$id1"
load "0:$rel:$c1" "0:$rel:$d2" "0:$rel:$(jq -c . <<<"$c1" | sed 's/,"time"/, "time"/')" "0:$rel:$c3" "0:$rel:$d4"
refuse '[M2] same id, same JSON but different bytes fails' 5 "$collision" versions

# --- Same CloudEvent id under another Kafka key: checked over the whole topic ------
# The republished copy carries Kafka key and partitionkey f0dd, so the entity
# filter for $rel alone drops it; the id check runs before that filter.
rel2=01a22161-fe80-7000-8000-00000000f0dd
rekeyed=$(jq -c --arg k "$rel2" '.partitionkey = $k | .data.relationshipId = $k | .subject = "relationship/" + $k' <<<"$c1")
load "0:$rel:$c1" "0:$rel:$d2" "0:$rel:$c3" "0:$rel:$d4" "1:$rel2:$rekeyed"
refuse 'same id under another key and partitionkey fails the version check' 5 "$collision" versions
refuse 'same id under another key and partitionkey fails the audit' 5 "$collision" created1 "$id1"
refuse 'same id under another key fails for that other entity too' 5 "$collision" \
  mn56_sc_versions "$topic" "$rel2" relationshipId 1
load "0:$rel:$c1" "0:$rel:$d2" "0:$rel:$c3" "0:$rel:$d4" "1:$rel2:$c1"
refuse 'same id and bytes under another Kafka key fails' 5 "$collision" versions

# --- [Medium 3] ai-team v2 JSON Schema validation -------------------------------------
check 'pinned ajv installs from scripts/mn56-event-schema/package-lock.json' mn56_sc_schema_install "$work/schema"
sc_schema_modules=$work/schema/node_modules
check 'vendored ai-team examples: valid pass, invalid fail' node scripts/mn56-event-schema.mjs "$sc_schema_modules" \
  config/contracts/social-service/schemas examples "$ex"
load "0:$rel:$c1" "0:$rel:$d2" "0:$rel:$c3" "0:$rel:$d4" "0:$blk:$b1"
both_schemas() { mn56_sc_schema "$topic" "$rel" && mn56_sc_schema "$topic" "$blk"; }
check 'observed follow and block events match the v2 schemas' both_schemas
# Each case: jq mutation of c1 <TAB> expected validator diagnostic (the ajv
# instancePath and keyword, or the missing-schema line).
while IFS=$'\t' read -r bad diagnostic; do
  load "0:$rel:$(jq -c "$bad" <<<"$c1")" "0:$rel:$d2"
  refuse "[M3] schema rejects: $bad" 1 "^SCHEMA FAIL event [^ ]+ .*$diagnostic" mn56_sc_schema "$topic" "$rel"
done <<'CASES'
.data.via = "FRIEND"	instancePath=/data/via keyword=enum
.data.mutual = "true"	instancePath=/data/mutual keyword=type
del(.subject)	instancePath=/ keyword=required must have required property 'subject'
del(.dataschema)	no schema for type "social[.]relationship[.]follow-created[.]v2" / dataschema undefined
.subject = "block/" + .partitionkey	instancePath=/subject keyword=pattern
.data.activatedAt = "yesterday"	instancePath=/data/activatedAt keyword=format
.data.extra = 1	instancePath=/data keyword=additionalProperties
CASES
load "0:$rel:$(jq -c '.data.reason = "GONE"' <<<"$d2")"
refuse '[M3] schema rejects follow-deleted reason outside the enum' 1 'instancePath=/data/reason keyword=enum' \
  mn56_sc_schema "$topic" "$rel"

# --- refuse itself: a missing validator or a failed Kafka read is not a rejection ---
refuse_counts_as_failure() { # COMMAND...: refuse must record exactly one failure for it
  local before=$failures
  refuse self-test 1 'instancePath=/data/via keyword=enum' "$@" >/dev/null
  (( failures == before + 1 )) || return
  failures=$before
}
# shellcheck disable=SC2317,SC2329 # The inner e2e_kafka replaces the mock under mn56_sc_schema.
kafka_down() ( e2e_kafka() { return 1; }; mn56_sc_schema "$topic" "$rel" )
load "0:$rel:$(jq -c '.data.via = "FRIEND"' <<<"$c1")" "0:$rel:$d2"
check 'refuse self-test: a missing validator function (exit 127) fails' \
  refuse_counts_as_failure mn56_sc_schema_removed "$topic" "$rel"
check 'refuse self-test: a failed Kafka read (exit 4) fails' refuse_counts_as_failure kafka_down
check 'refuse self-test: another diagnostic with the same exit fails' refuse_counts_as_failure \
  bash -c 'echo "SCHEMA FAIL event x (t): instancePath=/data/mutual keyword=type"; exit 1'
registered_types() {
  local registered vendored
  registered=$(jq -r '.plannedTopics[] | select(.name == "social.relationship.events") | .eventTypes[]' \
    config/kafka/topic-contracts.json | sort)
  vendored=$(find config/contracts/social-service/schemas -name 'social.relationship.*.v2.schema.json' -printf '%f\n' |
    sed 's/[.]schema[.]json$//' | sort)
  [[ -n $registered && $registered == "$vendored" ]]
}
check 'topic-contracts.json registers exactly the vendored relationship v2 types' registered_types
check 'E2E states follow-requested.v2 and block-deleted.v2 are not observed' \
  grep -q 'follow-requested.v2 and block-deleted.v2: not observed' scripts/mn56-social-content-e2e.sh

# Content registration is deliberately replayed by the lease test.
topic=content.catalog.events
content_versions() { mn56_sc_versions "$topic" "$rel" contentId '1 2'; }
registered=$(jq -cn --arg key "$rel" '{id:"reg",partitionkey:$key,data:{contentId:$key,version:1}}')
approved=$(jq -c '.id="approval" | .data.version=2' <<<"$registered")
load "0:$rel:$registered" "0:$rel:$registered" "0:$rel:$approved"
check 'Content replay retains versions 1 2' content_versions
load "0:$rel:$registered" "0:$rel:$approved" "0:$rel:$(jq -c '.id="other"' <<<"$approved")"
refuse 'Content duplicate approval version fails' 1 'versions: \[1 2 2\]' content_versions
load "0:$rel:$registered" "0:$rel:$approved" "0:$rel:$(jq -c '.id="extra" | .data.version=3' <<<"$approved")"
refuse 'Content unexpected version fails' 1 'versions: \[1 2 3\]' content_versions

if (( failures > 0 )); then printf '%s check(s) failed.\n' "$failures"; exit 1; fi
echo 'All Social and Content event checks passed.'
