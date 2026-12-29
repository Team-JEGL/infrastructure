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
# Only the tunnel in the launch definition may join another namespace, and only that of nginx.
printf 'services: {cloudflared: {network_mode: "service:nginx"}}\n' >"$fixtures/compose.launch.yaml"
bash "$fixtures/scripts/web-port-check.sh"
rm "$fixtures/compose.launch.yaml"
deny_compose compose.launch.yaml 'services: {probe: {network_mode: "service:nginx"}}' 'unreviewed network mode'
deny_compose compose.launch.yaml 'services: {cloudflared: {network_mode: "service:web-bff"}}' 'unreviewed network mode'
deny_compose compose.other.yaml 'services: {cloudflared: {network_mode: "service:nginx"}}' 'unreviewed network mode'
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
# The client certificate that nginx presents to the BFF.
openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=edge-client \
  -keyout "$fixtures/mock/client.key" -out "$fixtures/mock/client.pem" 2>/dev/null
timeout 90 docker run --rm -i --pull never --network none \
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
cp /mock/client.pem /etc/nginx/web-bff-client.crt
cp /mock/client.key /etc/nginx/web-bff-client.key
echo '127.0.0.1 web-bff.internal' >>/etc/hosts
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
ssl_client_certificate /mock/client.pem;
ssl_verify_client on;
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
        location ~ ^/api/v1/(me/profile|auth/logout|registrations|email-verifications)$ {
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
        return 200 "$request_method $request_uri $http_content_type $http_origin $http_sec_fetch_site $http_x_csrf_token $http_cookie $http_x_original_match $http_x_test_body [$http_idempotency_key$http_authorization$http_x_other]";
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
      --header 'X-Forwarded-Prefix: /evil' --header 'CF-Connecting-IP: 8.8.8.8' \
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
logged() {
    tail -n 1 /var/log/nginx/web-edge.log | grep -Eq "$1" || { echo "Unexpected log, wanted: $1"; exit 1; }
}
proto=http reject ggyaal.com / 403
logged '^403 - - [0-9.]+ GET page proto$'
ray= reject ggyaal.com / 403
logged '^403 - - [0-9.]+ GET page ray$'
expect / SPA
expect /profile SPA
expect "/verify?token=fake" SPA
expect /assets/app.js JS
start_mock bff
# The mock refuses clients without the certificate, so every proxied answer below proves mTLS.
[ "$(curl -s -o /dev/null -w '%{http_code}' --cacert /mock/ca.pem https://web-bff.internal:29081/api/v1/session)" = 400 ]
: >/tmp/requests
probe() {
    route=$1
    shift
    curl --silent --show-error --path-as-is --max-time 3 --noproxy '*' \
        -D /tmp/headers -o /tmp/body -w '%{http_code}' \
        -H "Host: ${probe_host:-ggyaal.com}" -H 'CF-Ray: test' -H 'X-Forwarded-Proto: https' \
        -H "CF-Connecting-IP: ${client_ip-8.8.8.8}" "$@" "http://127.0.0.1:8080$route"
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
    logged '^405 - - [0-9.]+ other asset ok$'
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
grep -Eq '^200 200 [0-9]+[.][0-9]+ [0-9]+[.][0-9]+ GET api ok$' /var/log/nginx/web-edge.log
grep -Eq '^200 - - [0-9]+[.][0-9]+ GET asset ok$' /var/log/nginx/web-edge.log
check_log_fields() {
    awk 'NF != 7 || $6 !~ /^(page|asset|api|verification|registration|email-verification)$/ ||
        $7 !~ /^(ok|proto|ray|peer|missing|multiple|invalid|nonpublic)$/ {exit 1}' /var/log/nginx/web-edge.log
}
check_log_fields
[ "$(probe /api/v1/auth/login)" = 302 ]
header 'Location: https://issuer.invalid/login?state=fake'
header 'Set-Cookie: sid=fake; Path=/; Secure; HttpOnly; SameSite=Lax'
header 'Referrer-Policy: no-referrer'
for route in session 'auth/callback?code=fake%2B%2F%3D&state=test%26x%3Fy'; do
    expect "/api/v1/$route" "/api/v1/$route ggyaal.com https [8.8.8.8] ggyaal.com 443 test=fake fake"
done
# The mock echoes every client address header, so the brackets must hold only the verified address.
client_address() {
    expected=$1
    shift
    [ "$(probe /api/v1/session -H 'X-Forwarded-For: 198.51.100.1, 198.51.100.2' \
        -H 'X-Real-IP: 198.51.100.3' -H 'Forwarded: for=198.51.100.4' "$@")" = 200 ]
    grep -Fq " [$expected] " /tmp/body || { echo "Unexpected client address: $(cat /tmp/body)"; exit 1; }
}
# Visitor fixtures are well-known public DNS addresses. The container has no external network.
client_address 8.8.8.8
client_ip=1.1.1.1 client_address 1.1.1.1
client_ip=2001:4860:4860::8888 client_address 2001:4860:4860::8888
client_ip=2606:4700:4700:0:0:0:0:1111 client_address 2606:4700:4700::1111
client_ip=2001:4860:4860::ABCD client_address 2001:4860:4860::abcd
client_ip=::ffff:9.9.9.9 client_address ::ffff:9.9.9.9
# nginx drops header names with underscores, so this alias cannot replace or duplicate the real one.
client_address 8.8.8.8 -H 'CF_Connecting_IP: 1.1.1.1'
: >/tmp/requests
rm -f /tmp/denied.body /tmp/denied.headers
no_client_address() {
    reason=$1
    shift
    [ "$(probe "${route_under_test:-/api/v1/session}" -H 'X-Forwarded-For: 1.1.1.1' -H 'X-Real-IP: 1.1.1.1' \
        -H 'Forwarded: for=1.1.1.1' "$@")" = 403 ] || { echo "Unverified client accepted: $reason ${client_ip-} $*"; exit 1; }
    logged "^403 - - [0-9.]+ GET api $reason\$"
    # Every reason must look the same from outside.
    grep -vi '^date:' /tmp/headers >/tmp/current.headers
    if [ ! -e /tmp/denied.body ]; then
        cp /tmp/body /tmp/denied.body
        cp /tmp/current.headers /tmp/denied.headers
    fi
    cmp /tmp/body /tmp/denied.body
    cmp /tmp/current.headers /tmp/denied.headers
}
long=$(printf '%04000d' 0 | sed 's/00000/:8888/g')
for bad in spoof 8.8.8.8:443 '[2001:4860:4860::8888]' "2001:4860:4860$long" "::$(printf '%04000d' 0)"; do
    client_ip=$bad no_client_address invalid
done
# The first and last address of each denied block, plus values that only look like addresses.
for bad in 999.0.0.1 2001:4860::1::1 1:2:3:4:5:6:7:8:9 \
    0.0.0.0 0.255.255.255 10.0.0.0 10.255.255.255 100.64.0.0 100.127.255.255 127.0.0.1 127.255.255.255 \
    169.254.0.0 169.254.255.255 172.16.0.0 172.31.255.255 192.0.0.0 192.0.0.255 192.0.2.0 192.0.2.255 \
    192.31.196.0 192.31.196.255 192.52.193.0 192.52.193.255 192.88.99.0 192.88.99.255 \
    192.168.0.0 192.168.255.255 192.175.48.0 192.175.48.255 198.18.0.0 198.19.255.255 \
    198.51.100.0 198.51.100.255 203.0.113.0 203.0.113.255 224.0.0.0 239.255.255.255 240.0.0.0 255.255.255.255 \
    :: ::1 64:ff9b::808:808 64:ff9b:1::1 100::1 100:0:0:1::1 1fff:ffff::1 \
    2001::1 2001:1::1 2001:2::1 2001:3::1 2001:4:112::1 2001:10::1 2001:20::1 2001:30::1 2001:1ff:ffff::1 \
    2001:db8::1 2001:db8:ffff::1 2002:808:808::1 2620:4f:8000::1 3fff::1 3fff:fff:ffff::1 \
    4000::1 5f00::1 fc00::1 fdff::1 fe80::1 ff02::1 \
    ::ffff:0.0.0.1 ::ffff:10.0.0.1 ::ffff:100.64.0.1 ::ffff:127.0.0.1 ::ffff:169.254.0.1 ::ffff:172.16.0.1 \
    ::ffff:192.0.2.1 ::ffff:192.168.0.1 ::ffff:198.18.0.1 ::ffff:198.51.100.1 ::ffff:203.0.113.1 \
    ::ffff:224.0.0.1 ::ffff:240.0.0.1 ::ffff:a00:1; do
    client_ip=$bad no_client_address nonpublic
done
client_ip='' no_client_address missing
client_ip='' no_client_address missing -H 'CF-Connecting-IP;'
client_ip='' no_client_address missing -H 'CF_Connecting_IP: 8.8.8.8'
client_ip='8.8.8.8, 1.1.1.1' no_client_address multiple
# Repeated headers are ambiguous even when every value is valid or one is empty.
no_client_address multiple -H 'CF-Connecting-IP: 1.1.1.1'
no_client_address multiple -H 'cf-connecting-ip: 1.1.1.1'
no_client_address multiple -H 'Cf-CoNnEcTiNg-Ip: 8.8.8.8'
no_client_address multiple -H 'CF-Connecting-IP;'
client_ip='' no_client_address multiple -H 'cf-connecting-ip;' -H 'CF-Connecting-IP: 8.8.8.8'
# Another peer cannot name a visitor, not even from the rest of the loopback block.
no_client_address peer --interface 127.0.0.2
for route_under_test in /api/v1/auth/login '/api/v1/auth/callback?code=fake&state=test'; do
    client_ip='' no_client_address missing
done
unset route_under_test
[ ! -s /tmp/requests ]
# Neighbours of denied blocks stay usable. These strings are header values only, never contacted.
for good in 9.255.255.255 11.0.0.0 100.63.255.255 100.128.0.0 172.15.255.255 172.32.0.0 192.0.1.0 192.0.3.0 \
    198.17.255.255 198.20.0.0 223.255.255.255 2001:200::1 2001:db7::1 2001:db9::1 2003::1 3fff:1000::1; do
    client_ip=$good client_address "$good"
done
[ "$(client_ip='' probe /)" = 200 ]
logged '^200 - - [0-9.]+ GET page missing$'
check_log_fields
for file in /var/log/nginx/web-edge.log /tmp/edge-error.log; do
    if grep -Fq -e 8.8.8.8 -e 1.1.1.1 -e 9.9.9.9 -e 192.0.2. -e 198.51.100. -e 4860 -e 4700 -e code=fake "$file"; then
        echo "Client address or query logged: $file" >&2
        exit 1
    fi
done
echo 'Client address forwarding and spoof rejection OK'
[ "$(probe /api/v1/me/profile)" = 200 ]
[ "$(cat /tmp/body)" = /api/v1/me/profile ]
signup_key=01900000-0000-7000-8000-0123456789ab
write_probe() {
    [ "$(probe "$1" -X "$2" -H "Content-Type: $3" -H 'Origin: https://ggyaal.com' \
        -H 'Sec-Fetch-Site: same-origin' -H 'X-CSRF-Token: fake' -H 'Cookie: sid=fake' \
        -H 'If-Match: "v1"' -H "Idempotency-Key: $signup_key" -H 'Authorization: Bearer fake' -H 'X-Other: fake' \
        --data-binary "$4")" = 200 ]
    # The key belongs to a registration only. Every other header of the request is dropped.
    [ "$(cat /tmp/body)" = "$2 $1 $3 https://ggyaal.com same-origin fake sid=fake \"v1\" $4 [${5:-}]" ]
}
write_probe /api/v1/auth/logout POST application/x-www-form-urlencoded 'confirm=true'
write_probe /api/v1/me/profile PATCH application/merge-patch+json '{"name":"test"}'

# Sign-up. The marker files are those of scripts/launch-web.sh signup.
registrations=/api/v1/registrations
verifications=/api/v1/email-verifications
signup() { # EXPECTED ROUTE [CURL ARGS]
    want=$1
    signup_route=$2
    shift 2
    got=$(probe "$signup_route" -X POST -H 'Content-Type: application/json' --data-binary "{\"token\":\"$marker\"}" "$@")
    [ "$got" = "$want" ] || { echo "Sign-up $signup_route: HTTP $got, expected $want"; exit 1; }
}
no_upstream() { # Nothing since the last call reached the BFF, and no log holds the token.
    [ ! -s /tmp/requests ] || { echo 'A refused sign-up request reached the BFF'; exit 1; }
    check_privacy
}
open_signup() { touch "/srv/web/.$1-open"; }
: >/tmp/requests
signup 404 $registrations -H "Idempotency-Key: $signup_key"
logged '^404 - - [0-9.]+ POST registration ok$'
signup 404 $verifications
logged '^404 - - [0-9.]+ POST email-verification ok$'
# A link is not a marker.
ln -s /srv/web/current/.edge-ready /srv/web/.email-verification-open
signup 404 $verifications
rm /srv/web/.email-verification-open
no_upstream

open_signup email-verification
signup 404 $registrations -H "Idempotency-Key: $signup_key"
no_upstream
write_probe $verifications POST application/json '{"token":"fake"}'
logged '^200 200 [0-9.]+ [0-9.]+ POST email-verification ok$'
open_signup registration
write_probe $registrations POST application/json '{"email":"fake"}' "$signup_key"
logged '^200 200 [0-9.]+ [0-9.]+ POST registration ok$'
: >/tmp/requests

for method in GET HEAD PUT PATCH DELETE OPTIONS; do
    for signup_route in $registrations $verifications; do
        if [ $method = HEAD ]; then set -- --head; else set -- -X $method; fi
        [ "$(probe $signup_route -H "Idempotency-Key: $signup_key" "$@")" = 404 ] || { echo "$method $signup_route is open"; exit 1; }
    done
done
for bad in $registrations/ $verifications/ $registrations/x $registrations-extra $verifications-extra /api/v1/registration \
    /api/v1/email-verification /API/v1/registrations /api/v1/Registrations /api/v1/EMAIL-VERIFICATIONS /api/registrations \
    /api/v2/registrations /registrations/api/v1/registrations /api/v1/accounts "$registrations?" "$registrations?a=b" \
    "$verifications?token=$marker"; do
    case $bad in
        # Outside /api this is a page, and a POST to a file is refused.
        /registrations/*) signup 405 "$bad" -H "Idempotency-Key: $signup_key" ;;
        *) signup 404 "$bad" -H "Idempotency-Key: $signup_key" ;;
    esac
done
for bad in /api/v1//registrations /api/v1/./registrations /x/../api/v1/registrations /api/v1/%72egistrations \
    /api/v1/registrations%2f /api/v1/registrations%00 '/api/v1/registrations;x' /api/v1/email%2dverifications; do
    signup 400 "$bad" -H "Idempotency-Key: $signup_key"
done
no_upstream

# nginx refuses these before they count towards the limit.
signup 400 $registrations
signup 400 $registrations -H 'Idempotency-Key;'
signup 400 $registrations -H "Idempotency_Key: $signup_key"
for bad in x "$signup_key,$signup_key" "$signup_key-" "x$signup_key" "$(printf '%04000d' 0)" \
    01900000-0000-7000-8000-0123456789AB 01900000-0000-4000-8000-0123456789ab 01900000-0000-7000-c000-0123456789ab \
    01900000000070008000000000000000 '{01900000-0000-7000-8000-0123456789ab}'; do
    signup 400 $registrations -H "Idempotency-Key: $bad"
done
signup 400 $registrations -H "Idempotency-Key: $signup_key" -H "Idempotency-Key: $signup_key"
signup 400 $registrations -H "Idempotency-Key: $signup_key" -H 'idempotency-key: 01900000-0000-7000-8000-0123456789ac'
signup 400 $registrations -H "Idempotency-Key: $signup_key" -H 'IDEMPOTENCY-KEY;'
client_ip='' signup 403 $registrations -H "Idempotency-Key: $signup_key"
client_ip='' signup 403 $verifications
no_upstream
head -c 8193 /dev/zero | tr '\0' a >/tmp/large
for signup_route in $registrations $verifications; do
    for header in 'X-Other: x' 'Transfer-Encoding: chunked'; do
        [ "$(probe $signup_route -X POST -H "Idempotency-Key: $signup_key" -H "$header" --data-binary @/tmp/large)" = 413 ]
    done
done
no_upstream

# 31 at once, then 429, for each of the two and each visitor. The body is what the site understands.
limit_reached() { # VISITOR ROUTE
    client_ip=$1
    count=0
    while signup_status=$(probe "$2" -X POST -H "Idempotency-Key: $signup_key" -H 'X-Forwarded-For: 1.0.0.1' \
        -H 'Content-Type: application/json' --data-binary "{\"token\":\"$marker\"}") && [ "$signup_status" = 200 ]; do
        count=$((count + 1))
        [ $count -le 40 ] || break
    done
    # One more is allowed every six seconds.
    if [ "$signup_status" != 429 ] || [ $count -lt 31 ] || [ $count -gt 35 ]; then
        echo "Limit for $1 at $2: $count, then HTTP $signup_status"
        exit 1
    fi
    header 'Retry-After: 60'
    header 'Content-Type: application/problem+json'
    [ "$(cat /tmp/body)" = '{"status":429,"code":"RATE_LIMITED"}' ]
    security_headers no-referrer
    unset client_ip
}
limit_reached 9.9.9.10 $registrations
logged '^429 - - [0-9.]+ POST registration ok$'
client_ip=9.9.9.11 signup 200 $registrations -H "Idempotency-Key: $signup_key"
client_ip=::ffff:9.9.9.10 signup 429 $registrations -H "Idempotency-Key: $signup_key"
# Verification still works for the visitor who used up the registrations.
client_ip=9.9.9.10 signup 200 $verifications
limit_reached 2001:4860:4860:1::1 $verifications
client_ip=2001:4860:4860:1:ffff::1 signup 429 $verifications
client_ip=2001:4860:4860:2::1 signup 200 $verifications
[ "$(client_ip=9.9.9.10 probe /api/v1/session)" = 200 ]
check_privacy
check_log_fields
if grep -Fq -e 9.9.9. -e 4860 -e "$signup_key" /var/log/nginx/web-edge.log; then echo 'Address or key logged'; exit 1; fi

# Only registration closes, at once. A closed site closes both.
rm /srv/web/.registration-open
: >/tmp/requests
signup 404 $registrations -H "Idempotency-Key: $signup_key"
no_upstream
signup 200 $verifications
open_signup registration
rm /srv/web/current/.edge-ready
: >/tmp/requests
signup 503 $registrations -H "Idempotency-Key: $signup_key"
signup 503 $verifications
no_upstream
touch /srv/web/current/.edge-ready
rm /srv/web/.registration-open /srv/web/.email-verification-open
signup 404 $registrations -H "Idempotency-Key: $signup_key"
signup 404 $verifications
no_upstream
echo 'Sign-up routes OK'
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
expect "$callback" "$callback ggyaal.com https [8.8.8.8] ggyaal.com 443 test=fake fake"
stop_mock
echo 'BFF stop, replacement identity rejection and restart OK'
for path in /api/v1/profiles/00000000-0000-7000-8000-000000000001/image /api/v1/profiles/me /api/v1/registrations /api/v1/accounts /api/v1/email-verifications /api/v1/spaces /api/v1/auth/backchannel-logout /api/v1/admin /actuator/health /.edge-ready /.env /assets/missing.js; do
    reject ggyaal.com "$path"
done

ln -s candidate /srv/web/swap
mv -Tf /srv/web/swap /srv/web/current
expect / NEXT
# A page opened before the switch still loads the assets under /srv/web/previous.
expect /assets/app.js JS
reject ggyaal.com /assets/missing.js
# nginx follows `current`, which every request above used, but no link inside a release.
mkdir -p /srv/web/candidate/assets /srv/outside
echo OUTSIDE >/srv/outside/leak.js
cp /srv/outside/leak.js /srv/web/candidate/assets/plain.js
expect /assets/plain.js OUTSIDE
for release in candidate previous; do
    ln -s /srv/outside/leak.js "/srv/web/$release/assets/leak.js"
    ln -s /srv/outside "/srv/web/$release/assets/dir"
    reject ggyaal.com /assets/leak.js
    reject ggyaal.com /assets/dir/leak.js
    rm "/srv/web/$release/assets/leak.js" "/srv/web/$release/assets/dir"
done
ln -s /srv/outside/leak.js /srv/web/candidate/leak.js
expect /leak.js NEXT
rm /srv/web/candidate/leak.js /srv/web/candidate/.edge-ready
ln -s /srv/outside/leak.js /srv/web/candidate/.edge-ready
reject ggyaal.com / 503
rm /srv/web/candidate/.edge-ready
touch /srv/web/candidate/.edge-ready
expect / NEXT
echo 'Links inside a release are not served'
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
