#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
image=nginx@sha256:7fc0fb4af7bf006aeb31aea88069976060f8f0a0a86b667126742cc17f4e31ae
bash scripts/web-port-check.sh
# No Docker daemon or port binding is involved in these negative cases.
for assignment in MN56_PORT_18086=8080 MN56_PORT_18087=29081 MAILPIT_HTTP_PORT=29081 \
    MN56_PORT_OFFSET=11001 MN56_PORT_OFFSET=10993 MN56_PORT_OFFSET=10638; do
  if env "$assignment" bash scripts/web-port-check.sh >/dev/null 2>&1; then
    echo "Reserved port accepted: $assignment" >&2
    exit 1
  fi
done
umask 077
fixtures=$(mktemp -d)
trap 'rm -rf -- "$fixtures"' EXIT
# Ephemeral test PKI. Only the public CA and mock server files enter the container.
mkdir "$fixtures/mock"
openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj /CN=test-ca -addext basicConstraints=critical,CA:TRUE \
  -keyout "$fixtures/ca.key" -out "$fixtures/mock/ca.pem" 2>/dev/null
for role in bff other untrusted; do
  host=web-bff.internal
  if [[ $role == other ]]; then host=other.internal; fi
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$host" \
    -keyout "$fixtures/mock/$role.key" -out "$fixtures/request" 2>/dev/null
  signer=(-CA "$fixtures/mock/ca.pem" -CAkey "$fixtures/ca.key")
  if [[ $role == untrusted ]]; then signer=(-signkey "$fixtures/mock/$role.key"); fi
  openssl x509 -req -in "$fixtures/request" "${signer[@]}" -days 1 \
    -extfile <(printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$host") \
    -out "$fixtures/mock/$role.pem" 2>/dev/null
done
timeout 45 docker run --rm -i --pull never --network none \
  -v "$fixtures/mock:/mock:ro" \
  -v "$PWD/config/web/ggyaal.conf:/edge.conf:ro" --entrypoint sh "$image" -eu <<'SH'
mkdir -p /srv/web/previous/assets /srv/web/candidate
ln -s previous /srv/web/current
echo NEXT >/srv/web/candidate/index.html
echo SPA >/srv/web/current/index.html
echo JS >/srv/web/current/assets/app.js
cat >/tmp/check.conf <<'NGINX'
events {}
http {
    include /edge.conf;
}
NGINX
cp /mock/ca.pem /etc/nginx/web-bff-ca.pem
nginx -t -c /tmp/check.conf
nginx -c /tmp/check.conf
start_mock() {
    : >/tmp/requests
    if [ "$1" = plain ]; then
        echo 'listen 127.0.0.1:29081;' >/tmp/listener
    else
        cat >/tmp/listener <<TLS
listen 127.0.0.1:29081 ssl;
ssl_certificate /mock/$1.pem;
ssl_certificate_key /mock/$1.key;
TLS
    fi
    cat >/tmp/mock.conf <<'NGINX'
pid /tmp/mock.pid;
daemon off;
master_process off;
error_log /dev/null;
events {}
http {
    log_format probe "$request $http_cookie $http_x_csrf_token";
    server {
        include /tmp/listener;
        access_log /tmp/requests probe;
        location / { return 200 "$request_uri $host $http_x_forwarded_proto [$http_forwarded$http_x_forwarded_for$http_x_real_ip$http_cf_connecting_ip$http_authorization$http_x_forwarded_prefix] $http_x_forwarded_host $http_x_forwarded_port $http_cookie $http_x_csrf_token"; }
    }
}
NGINX
    nginx -c /tmp/mock.conf &
    mock_pid=$!
    for i in $(seq 1 100); do
        if [ -s /tmp/mock.pid ] && kill -0 "$mock_pid"; then return; fi
        sleep 0.02
    done
    exit 1
}
stop_mock() {
    kill -QUIT "$mock_pid"
    wait "$mock_pid"
}
request() {
    wget -O - --header "Host: $1" --header 'Forwarded: host=invalid' \
      --header 'X-Forwarded-For: spoof' --header 'X-Real-IP: spoof' \
      --header 'X-Forwarded-Host: spoof' --header 'X-Forwarded-Port: 80' \
      --header 'X-Forwarded-Prefix: /evil' --header 'CF-Connecting-IP: spoof' \
      --header 'Authorization: Bearer fake' --header 'Cookie: test=fake' \
      --header 'X-CSRF-Token: fake' --header "CF-Ray: ${ray-test}" \
      --header "X-Forwarded-Proto: ${proto-https}" "http://127.0.0.1:8080$2"
}
expect() {
    actual=$(request ggyaal.com "$1" 2>/dev/null)
    [ "$actual" = "$2" ] || { echo "Unexpected response for $1: $actual"; exit 1; }
}
reject() {
    if request "$1" "$2" >/dev/null 2>/tmp/status; then exit 1; fi
    grep -q "${3:-404}" /tmp/status
}
reject ggyaal.com / 503
reject ggyaal.com /api/v1/session 503
touch /srv/web/current/.edge-ready /srv/web/candidate/.edge-ready
proto=http reject ggyaal.com / 403
ray= reject ggyaal.com / 403
expect / SPA
expect /profile SPA
expect "/verify?token=fake" SPA
expect /assets/app.js JS
start_mock bff
for route in session auth/login 'auth/callback?code=fake&state=test' auth/logout me/profile; do
    expect "/api/v1/$route" "/api/v1/$route ggyaal.com https [] ggyaal.com 443 test=fake fake"
done
callback='/api/v1/auth/callback?code=fake&state=test'
stop_mock
blocked_bff() {
    reject ggyaal.com /api/v1/session 502
    reject ggyaal.com "$callback" 502
}
blocked_bff
for occupant in plain other untrusted; do
    start_mock "$occupant"
    # Prove the replacement is actually listening before checking denial.
    nc -z -w 1 127.0.0.1 29081
    blocked_bff
    stop_mock
    if grep -aEq 'test=fake|/api/v1/|code=fake|state=test' /tmp/requests; then
        echo "Request leaked to $occupant" >&2
        exit 1
    fi
done
start_mock bff
expect "$callback" "$callback ggyaal.com https [] ggyaal.com 443 test=fake fake"
stop_mock
echo 'BFF stop, replacement identity rejection and restart OK'
for path in /api/v1/accounts /api/v1/email-verifications /api/v1/spaces /api/v1/auth/backchannel-logout /api/v1/admin /actuator/health /.edge-ready /.env /assets/missing.js; do
    reject ggyaal.com "$path"
done
reject invalid.example /
ln -s candidate /srv/web/swap
mv -Tf /srv/web/swap /srv/web/current
expect / NEXT
ln -s previous /srv/web/swap
mv -Tf /srv/web/swap /srv/web/current
expect / SPA
rm /srv/web/current/.edge-ready
reject ggyaal.com / 503
reject ggyaal.com /api/v1/session 503
echo 'web edge routing OK'
SH
