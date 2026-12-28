#!/usr/bin/env bash
set -euo pipefail
# Fixtures must not inherit the caller's direct assignments or offset.
for inherited in "${!MN56_PORT_@}"; do unset "$inherited"; done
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
tmp=$(mktemp -d)
fixtures=$tmp/.ai/worktree
trap 'rm -rf -- "$tmp"' EXIT
# Exercise both checks on disposable copies. No service is ever started.
mkdir -p "$fixtures/scripts"
cp scripts/{resource-stack,web-port-check}.sh "$fixtures/scripts/"
cp .env.example compose{,.local}.yaml "$fixtures/"
printf 'services:\n  probe:\n    image: scratch\n    network_mode: host\n' >"$fixtures/compose.bad.yaml"
if bash "$fixtures/scripts/web-port-check.sh" >"$fixtures/result" 2>&1; then exit 1; fi
grep -q 'host or unreviewed network mode' "$fixtures/result"
for hidden in .git .ai; do
  mkdir -p "$fixtures/$hidden/worktrees"
  cp "$fixtures/compose.bad.yaml" "$fixtures/$hidden/worktrees/"
done
rm "$fixtures/compose.bad.yaml"
bash "$fixtures/scripts/web-port-check.sh"
# Simulate a scan matching nothing while keeping Compose rendering intact.
sed 's/in compose_candidates():/in ():/' "$fixtures/scripts/web-port-check.sh" >"$fixtures/scripts/empty.sh"
if bash "$fixtures/scripts/empty.sh" >"$fixtures/result" 2>&1; then exit 1; fi
grep -q 'no Compose files inspected' "$fixtures/result"
# Inject EACCES at directory enumeration even when root could read mode 000.
mkdir "$tmp/inject"
cat >"$tmp/inject/sitecustomize.py" <<'PYTHON'
import errno
import os

scandir = os.scandir

def deny_scan(path):
    if isinstance(path, str) and os.path.basename(path) == "unreadable":
        raise PermissionError(errno.EACCES, "Permission denied", path)
    return scandir(path)

os.scandir = deny_scan
PYTHON
mkdir "$fixtures"/{.git,.ai}/unreadable
PYTHONPATH="$tmp/inject" bash "$fixtures/scripts/web-port-check.sh"
mkdir "$fixtures/nested" "$fixtures/nested/unreadable"
if PYTHONPATH="$tmp/inject" bash "$fixtures/scripts/web-port-check.sh" >"$fixtures/result" 2>&1; then
  echo 'Unreadable directory skipped' >&2
  exit 1
fi
grep -Fq 'cannot inspect ./nested/unreadable' "$fixtures/result"
mkdir "$fixtures"/{.github,.ai-x}
deny_compose() {
  printf '%s\n' "$2" >"$fixtures/$1"
  if bash "$fixtures/scripts/web-port-check.sh" >"$fixtures/result" 2>&1; then
    echo "Unsafe Compose accepted: $1" >&2
    exit 1
  fi
  grep -Fq "$3" "$fixtures/result"
  rm "$fixtures/$1"
}
deny_compose compose.merge.yaml 'x-n: &n {network_mode: host}
services: {probe: {<<: *n}}' 'unreviewed network mode'
deny_compose compose.ports.yaml 'x-p: &p {ports: ["0.0.0.0:8080:80"]}
services: {probe: {<<: *p}}' 'unreviewed host port'
deny_compose compose.ext.yaml 'services: {probe: {extends: base}}' 'extends is unsupported'
deny_compose compose.inc.yaml 'include: [base.yaml]' 'include is unsupported'
for name in compose.yml docker-compose.yaml nested/docker-compose.override.yml \
    .github/compose.yaml .ai-x/compose.yaml; do
  deny_compose "$name" 'services: {probe: {profiles: [hidden], network_mode: host}}' 'unreviewed network mode'
done
sed -i '/^services:$/a\  probe: {image: scratch, network_mode: host}' "$fixtures/compose.local.yaml"
if bash "$fixtures/scripts/web-port-check.sh" >"$fixtures/result" 2>&1; then exit 1; fi
grep -q 'rendered host network' "$fixtures/result"
echo 'static and rendered host network rejection OK'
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
echo CSS >/srv/web/current/assets/app.css
cat >/tmp/check.conf <<'NGINX'
error_log /tmp/edge-error.log info;
events {}
http {
    access_log /tmp/edge-access.log combined;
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
    log_format probe "$request $http_cookie $http_x_csrf_token $http_referer";
    server {
        include /tmp/listener;
        access_log /tmp/requests probe;
        location = /api/v1/auth/login {
            add_header Set-Cookie "sid=fake; Path=/; Secure; HttpOnly; SameSite=Lax";
            return 302 "https://issuer.invalid/login?state=fake";
        }
        location ~ ^/api/v1/(me/profile|auth/logout)$ {
            if ($request_method = GET) { return 200 "$request_uri"; }
            # Record the received precondition without applying it to the echo fixture.
            proxy_set_header X-Original-Match $http_if_match;
            proxy_set_header If-Match "";
            proxy_set_header X-Test-Body $request_body;
            proxy_pass http://127.0.0.1:29082;
        }
        location / { return 200 "$request_uri $host $http_x_forwarded_proto [$http_forwarded$http_x_forwarded_for$http_x_real_ip$http_cf_connecting_ip$http_authorization$http_x_forwarded_prefix] $http_x_forwarded_host $http_x_forwarded_port $http_cookie $http_x_csrf_token"; }
    }
    server {
        listen 127.0.0.1:29082;
        access_log off;
        return 200 "$request_method $request_uri $http_content_type $http_origin $http_sec_fetch_site $http_x_csrf_token $http_cookie $http_x_original_match $http_x_test_body";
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
      --header 'X-Forwarded-Prefix: /evil' --header 'CF-Connecting-IP: 203.0.113.7' \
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
probe() {
    route=$1
    shift
    curl --silent --show-error --path-as-is --max-time 3 --noproxy '*' \
        -D /tmp/headers -o /tmp/body -w '%{http_code}' \
        -H "Host: ${probe_host:-ggyaal.com}" -H 'CF-Ray: test' -H 'X-Forwarded-Proto: https' \
        -H "CF-Connecting-IP: ${client_ip-203.0.113.7}" "$@" "http://127.0.0.1:8080$route"
}
header() {
    tr -d '\r' </tmp/headers | grep -Fix "$1" >/dev/null || { echo "Missing $1"; exit 1; }
}
security_headers() {
    header 'Cache-Control: no-store'
    header "Referrer-Policy: ${1:-strict-origin}"
    header "Content-Security-Policy: frame-ancestors 'none'"
    header 'X-Content-Type-Options: nosniff'
}
for bad in '/a%2fb' '/a;b' '/a//b'; do
    [ "$(probe "$bad")" = 400 ]
done
for bad in '/x/../a' '/a\b'; do
    [ "$(probe / --request-target "$bad")" = 400 ]
done
# URL fragments are stripped by curl unless the raw request target is supplied.
[ "$(probe / --request-target '/api/v1/session#x')" = 400 ]
for bad in '/api//v1/session' '/api/v1/%73ession' '/x/../api/v1/session' \
    '/api/v1/./session' '/api/v1/session%0A' '/api/v1/session%0D%0A' \
    '/api/v1/session%3Fadmin' '/api/v1/session;admin' '/api/v1/session%2Fadmin' \
    '/api/v1/session/' '/API/v1/session' '/api/v1/session-extra' '/api/v1/auth/callback%23x' \
    '/api/v1/session%252Fadmin' '/api/v1/session%5Cadmin' '/api/v1/session%00'; do
    case "$(probe "$bad")" in 400|404) ;; *) echo "Unexpected route: $bad"; exit 1 ;; esac
done
[ ! -s /tmp/requests ]
for method in GETX SYNTHETIC-METHOD-MARKER "$(printf '%0512d' 0 | tr 0 Z)"; do
    [ "$(probe /assets/app.js -X "$method")" = 405 ]
    tail -n 1 /var/log/nginx/web-edge.log | grep -Eq '^405 - - [0-9.]+ other asset$'
done
# Check before mock restarts truncate the request log. The sentinel never goes to stdout.
marker=synthetic-verification-sentinel
verify_url="https://ggyaal.com/verify?token=$marker"
check_privacy() {
    for file in /var/log/nginx/web-edge.log /tmp/edge-access.log /tmp/edge-error.log /tmp/requests /tmp/body /tmp/headers; do
        rc=0
        grep -aFq "$marker" "$file" || rc=$?
        [ "$rc" = 1 ] || { echo "Verification marker check failed: $file" >&2; exit 1; }
    done
}
[ "$(probe "/$marker" --header "Cookie: sid=$marker" --header "Referer: $verify_url")" = 200 ]
check_privacy
[ "$(probe_host=invalid.example probe "/$marker")" = 404 ]
check_privacy
for suffix in '%zz' '%00'; do
    [ "$(probe "/$marker$suffix")" = 400 ]
    check_privacy
done
[ "$(probe "/$marker" -H 'Content-Length: invalid')" = 400 ]
check_privacy
[ "$(probe "/$marker" -X POST -H 'Content-Length: 2097152')" = 413 ]
check_privacy
long_target=$(printf '/%s%09000d' "$marker" 0)
[ "$(probe / --request-target "$long_target")" = 414 ]
check_privacy
for page in /verify /verify-email /VERIFY/; do
    [ "$(probe "$page?token=$marker")" = 200 ]
    header 'Referrer-Policy: no-referrer'
    header 'Cache-Control: no-store'
    check_privacy
done
[ "$(probe /api/v1/session -H "Referer: $verify_url")" = 200 ]
grep -q '/api/v1/session' /tmp/requests
check_privacy
for page in / /profile '/verify?token=fake' '/verify-email?token=fake'; do
    [ "$(probe "$page")" = 200 ]
    header 'Content-Type: text/html'
    case "$page" in
        /verify*) security_headers no-referrer ;;
        *) security_headers ;;
    esac
done
[ "$(probe /assets/app.js)" = 200 ]
security_headers
header 'Content-Type: application/javascript'
[ "$(probe /assets/app.css)" = 200 ]
security_headers
header 'Content-Type: text/css'
[ "$(probe /assets/missing.js)" = 404 ]
security_headers
grep -Eq '^200 200 [0-9]+[.][0-9]+ [0-9]+[.][0-9]+ GET api$' /var/log/nginx/web-edge.log
grep -Eq '^200 - - [0-9]+[.][0-9]+ GET asset$' /var/log/nginx/web-edge.log
awk 'NF != 6 || $6 !~ /^(page|asset|api|verification)$/ {exit 1}' /var/log/nginx/web-edge.log
[ "$(probe /api/v1/auth/login)" = 302 ]
header 'Location: https://issuer.invalid/login?state=fake'
header 'Set-Cookie: sid=fake; Path=/; Secure; HttpOnly; SameSite=Lax'
header 'Referrer-Policy: no-referrer'
for route in session 'auth/callback?code=fake%2B%2F%3D&state=test%26x%3Fy'; do
    expect "/api/v1/$route" "/api/v1/$route ggyaal.com https [203.0.113.7] ggyaal.com 443 test=fake fake"
done
# The mock echoes every client address header, so the brackets must hold only the verified address.
client_address() {
    expected=$1
    shift
    [ "$(probe /api/v1/session -H 'X-Forwarded-For: 198.51.100.1, 198.51.100.2' \
        -H 'X-Real-IP: 198.51.100.3' -H 'Forwarded: for=198.51.100.4' "$@")" = 200 ]
    grep -Fq " [$expected] " /tmp/body || { echo "Unexpected client address: $(cat /tmp/body)"; exit 1; }
}
client_address 203.0.113.7
client_ip=203.0.113.8 client_address 203.0.113.8
client_ip=2001:db8:1:2::7 client_address 2001:db8:1:2::7
client_ip=2001:DB8:1:2:0:0:0:7 client_address 2001:db8:1:2::7
client_ip=::ffff:203.0.113.9 client_address ::ffff:203.0.113.9
: >/tmp/requests
no_client_address() {
    [ "$(probe /api/v1/session -H 'X-Forwarded-For: 198.51.100.1' -H 'X-Real-IP: 198.51.100.3' \
        -H 'Forwarded: for=198.51.100.4' "$@")" = 403 ] || { echo "Unverified client accepted: $*"; exit 1; }
    tail -n 1 /var/log/nginx/web-edge.log | grep -Eq '^403 - - [0-9.]+ GET api$'
}
for bad in '' spoof 999.0.0.1 203.0.113.7:443 '[2001:db8::7]' 2001:db8::7::1 \
    '203.0.113.7, 198.51.100.1' 0.0.0.0 10.0.0.1 100.64.0.1 127.0.0.1 169.254.0.1 172.16.0.1 \
    192.168.0.1 :: ::1 fd00::1 fe80::1 ::ffff:10.0.0.1; do
    client_ip=$bad no_client_address
done
# A repeated header is ambiguous even when both values are valid.
no_client_address -H 'CF-Connecting-IP: 198.51.100.1'
# Another peer cannot name a visitor, not even from the rest of the loopback block.
no_client_address --interface 127.0.0.2
[ ! -s /tmp/requests ]
[ "$(client_ip='' probe /)" = 200 ]
if grep -Eq '203[.]0[.]113[.]|198[.]51[.]100[.]|2001:db8' /var/log/nginx/web-edge.log /tmp/edge-error.log; then
    echo 'Client address logged' >&2
    exit 1
fi
echo 'Client address forwarding and spoof rejection OK'
[ "$(probe /api/v1/me/profile)" = 200 ]
[ "$(cat /tmp/body)" = /api/v1/me/profile ]
write_probe() {
    [ "$(probe "$1" -X "$2" -H "Content-Type: $3" -H 'Origin: https://ggyaal.com' \
        -H 'Sec-Fetch-Site: same-origin' -H 'X-CSRF-Token: fake' -H 'Cookie: sid=fake' \
        -H 'If-Match: "v1"' --data-binary "$4")" = 200 ]
    [ "$(cat /tmp/body)" = "$2 $1 $3 https://ggyaal.com same-origin fake sid=fake \"v1\" $4" ]
}
write_probe /api/v1/auth/logout POST application/x-www-form-urlencoded 'confirm=true'
write_probe /api/v1/me/profile PATCH application/merge-patch+json '{"name":"test"}'
callback='/api/v1/auth/callback?code=fake&state=test'
stop_mock
blocked_bff() {
    reject ggyaal.com /api/v1/session 502
    reject ggyaal.com "$callback" 502
}
blocked_bff
[ "$(probe /api/v1/session -H "Referer: $verify_url")" = 502 ]
security_headers no-referrer
check_privacy
echo 'Verification link and downstream Referer/log checks OK'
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
expect "$callback" "$callback ggyaal.com https [203.0.113.7] ggyaal.com 443 test=fake fake"
stop_mock
echo 'BFF stop, replacement identity rejection and restart OK'
for path in /api/v1/registrations /api/v1/accounts /api/v1/email-verifications /api/v1/spaces /api/v1/auth/backchannel-logout /api/v1/admin /actuator/health /.edge-ready /.env /assets/missing.js; do
    reject ggyaal.com "$path"
done

ln -s candidate /srv/web/swap
mv -Tf /srv/web/swap /srv/web/current
expect / NEXT
ln -s previous /srv/web/swap
mv -Tf /srv/web/swap /srv/web/current
expect / SPA
rm /srv/web/current/.edge-ready
reject ggyaal.com / 503
reject ggyaal.com /api/v1/session 503
[ "$(probe /)" = 503 ]
security_headers
echo 'web edge routing OK'
SH
