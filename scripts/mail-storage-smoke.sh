#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
umask 077
work=$(mktemp -d)
export SEAWEED_S3_CONFIG="$work/seaweed-s3.json"
export MAILPIT_SMTP_PORT=11025 MAILPIT_HTTP_PORT=18025 SEAWEED_S3_PORT=18333
project_suffix=${work##*.}
compose=(docker compose -f compose.mail-storage.yaml -p "mail-storage-${project_suffix,,}")

cleanup() {
  local result=$?
  if (( result != 0 )); then
    "${compose[@]}" ps >&2 || true
  fi
  "${compose[@]}" down --volumes --remove-orphans || result=1
  rm -rf -- "$work"
  exit "$result"
}
trap cleanup EXIT

user_key=$(openssl rand -hex 12)
user_secret=$(openssl rand -hex 24)
notification_key=$(openssl rand -hex 12)
notification_secret=$(openssl rand -hex 24)
jq -n --arg uk "$user_key" --arg us "$user_secret" \
  --arg nk "$notification_key" --arg ns "$notification_secret" '
  def identity($bucket; $key; $secret):
    {name: $bucket, credentials: [{accessKey: $key, secretKey: $secret}],
     actions: (["Read", "Write", "List"] | map(. + ":" + $bucket))};
  {identities: [identity("user-service"; $uk; $us),
                identity("notification-service"; $nk; $ns)]}
' > "$SEAWEED_S3_CONFIG"

mapfile -t images < <("${compose[@]}" config --images)
[[ ${#images[@]} -eq 2 ]]
for image in "${images[@]}"; do
  [[ $image =~ :v?[0-9]+\.[0-9]+(\.[0-9]+)?@sha256:[0-9a-f]{64}$ ]]
  docker buildx imagetools inspect --raw "$image" |
    jq -e 'any(.manifests[].platform; .os == "linux" and .architecture == "arm64")' >/dev/null
  printf 'Verified linux/arm64 manifest for %s\n' "$image"
done

"${compose[@]}" up -d --wait --wait-timeout 90
python3 - <<'PY'
import json
import os
import smtplib
import time
from email.message import EmailMessage
from urllib.request import urlopen

message = EmailMessage()
message["From"] = "sender@example.test"
message["To"] = "recipient@example.test"
message["Subject"] = "Phase 04 SMTP smoke test"
message.set_content("Disposable CI message")
with smtplib.SMTP("127.0.0.1", int(os.environ["MAILPIT_SMTP_PORT"]), timeout=5) as smtp:
    smtp.send_message(message)

endpoint = f'http://127.0.0.1:{os.environ["MAILPIT_HTTP_PORT"]}/api/v1/messages'
for _ in range(20):
    with urlopen(endpoint, timeout=5) as response:
        messages = json.load(response)["messages"] or []
    if any(
        item["Subject"] == message["Subject"]
        and any(recipient["Address"] == message["To"] for recipient in item["To"])
        for item in messages
    ):
        print("Mailpit captured the SMTP message with the expected recipient and subject")
        break
    time.sleep(0.5)
else:
    raise SystemExit("Mailpit did not return the expected SMTP message")
PY

export AWS_REGION=us-east-1 AWS_EC2_METADATA_DISABLED=true AWS_MAX_ATTEMPTS=1
export AWS_CONFIG_FILE="$work/aws-config" AWS_SHARED_CREDENTIALS_FILE="$work/aws-credentials"
export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SESSION_TOKEN AWS_SECURITY_TOKEN
printf '[default]\ns3 =\n    addressing_style = path\n    signature_version = s3v4\n' > "$AWS_CONFIG_FILE"
s3_endpoint="http://127.0.0.1:$SEAWEED_S3_PORT"
s3() {
  aws --no-cli-pager --endpoint-url "$s3_endpoint" --cli-connect-timeout 5 --cli-read-timeout 15 "$@"
}
expect_s3_error() {
  local code=$1
  shift
  if "$@" >"$work/s3-error" 2>&1 || ! grep -Fq "($code)" "$work/s3-error"; then
    printf 'Expected S3 %s for %s\n' "$code" "$*" >&2
    return 1
  fi
}

printf 'Phase 05 S3 smoke test\n' > "$work/payload"
export AWS_ACCESS_KEY_ID="$user_key" AWS_SECRET_ACCESS_KEY="$user_secret"
s3 s3api put-object --bucket user-service --key smoke.txt --body "$work/payload" >/dev/null
s3 s3api get-object --bucket user-service --key smoke.txt "$work/download" >/dev/null
cmp "$work/payload" "$work/download"
presigned=$(s3 s3 presign s3://user-service/smoke.txt --expires-in 120)
curl --fail --silent --max-time 15 --output "$work/presigned" "$presigned"
cmp "$work/payload" "$work/presigned"
expect_s3_error AccessDenied s3 --no-sign-request s3api get-object --bucket user-service --key smoke.txt "$work/anonymous"
printf 'Verified S3 put, get, presigned GET and anonymous denial\n'

dd if=/dev/zero of="$work/part1" bs=1M count=5 status=none
upload_id=$(s3 s3api create-multipart-upload --bucket user-service --key multipart --query UploadId --output text)
etag1=$(s3 s3api upload-part --bucket user-service --key multipart --upload-id "$upload_id" \
  --part-number 1 --body "$work/part1" --query ETag --output text)
etag2=$(s3 s3api upload-part --bucket user-service --key multipart --upload-id "$upload_id" \
  --part-number 2 --body "$work/payload" --query ETag --output text)
jq -n --arg first "$etag1" --arg second "$etag2" \
  '{Parts: [{PartNumber: 1, ETag: $first}, {PartNumber: 2, ETag: $second}]}' > "$work/parts.json"
s3 s3api complete-multipart-upload --bucket user-service --key multipart --upload-id "$upload_id" \
  --multipart-upload "file://$work/parts.json" >/dev/null
cat "$work/part1" "$work/payload" > "$work/expected-multipart"
s3 s3api get-object --bucket user-service --key multipart "$work/multipart" >/dev/null
cmp "$work/expected-multipart" "$work/multipart"
printf 'Verified two-part S3 upload and byte-for-byte download\n'

export AWS_ACCESS_KEY_ID="$notification_key" AWS_SECRET_ACCESS_KEY="$notification_secret"
s3 s3api put-object --bucket notification-service --key smoke.txt --body "$work/payload" >/dev/null
s3 s3api get-object --bucket notification-service --key smoke.txt "$work/notification" >/dev/null
cmp "$work/payload" "$work/notification"
expect_s3_error AccessDenied s3 s3api list-objects-v2 --bucket user-service
expect_s3_error AccessDenied s3 s3api get-object --bucket user-service --key smoke.txt "$work/cross-read"
expect_s3_error AccessDenied s3 s3api put-object --bucket user-service --key smoke.txt --body "$work/payload"
expect_s3_error AccessDenied s3 s3api delete-object --bucket user-service --key smoke.txt
s3 s3api delete-object --bucket notification-service --key smoke.txt >/dev/null
expect_s3_error NoSuchKey s3 s3api get-object --bucket notification-service --key smoke.txt "$work/deleted-notification"

export AWS_ACCESS_KEY_ID="$user_key" AWS_SECRET_ACCESS_KEY="$user_secret"
expect_s3_error AccessDenied s3 s3api list-objects-v2 --bucket notification-service
expect_s3_error AccessDenied s3 s3api put-object --bucket notification-service --key smoke.txt --body "$work/payload"
printf 'Verified per-service S3 credentials and cross-bucket denial\n'

before=$("${compose[@]}" ps -q seaweedfs)
"${compose[@]}" up -d --force-recreate --wait --wait-timeout 90 seaweedfs
after=$("${compose[@]}" ps -q seaweedfs)
[[ -n $before && -n $after && $before != "$after" ]]
s3 s3api get-object --bucket user-service --key smoke.txt "$work/persisted" >/dev/null
cmp "$work/payload" "$work/persisted"
s3 s3api get-object --bucket user-service --key multipart "$work/persisted-multipart" >/dev/null
cmp "$work/expected-multipart" "$work/persisted-multipart"
printf 'Verified S3 persistence across container recreation\n'

s3 s3api delete-object --bucket user-service --key smoke.txt >/dev/null
s3 s3api delete-object --bucket user-service --key multipart >/dev/null
expect_s3_error NoSuchKey s3 s3api get-object --bucket user-service --key smoke.txt "$work/deleted"
expect_s3_error NoSuchKey s3 s3api get-object --bucket user-service --key multipart "$work/deleted-multipart"
printf 'Verified S3 deletion for both services\n'
