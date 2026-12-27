#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
image=nginx@sha256:7fc0fb4af7bf006aeb31aea88069976060f8f0a0a86b667126742cc17f4e31ae
bash scripts/web-port-check.sh
timeout 45 docker run --rm -i --pull never --network none \
  -v "$PWD/config/web/ggyaal.conf:/edge.conf:ro" --entrypoint sh "$image" -eu <<'SH'
mkdir -p /srv/web/previous/assets /srv/web/candidate
ln -s previous /srv/web/current
echo NEXT >/srv/web/candidate/index.html
echo SPA >/srv/web/current/index.html
echo JS >/srv/web/current/assets/app.js
cat >/tmp/check.conf <<'NGINX'
events {}
http {
    upstream web_bff { server 127.0.0.1:29081; }
    include /edge.conf;
    server {
        listen 127.0.0.1:29081;
        access_log off;
        location / { return 200 "$request_uri $host $http_x_forwarded_proto [$http_forwarded$http_x_forwarded_for$http_x_real_ip$http_cf_connecting_ip$http_authorization$http_x_forwarded_prefix] $http_x_forwarded_host $http_x_forwarded_port $http_cookie $http_x_csrf_token"; }
    }
}
NGINX
nginx -t -c /tmp/check.conf
nginx -c /tmp/check.conf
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
for route in session auth/login 'auth/callback?code=fake&state=test' auth/logout me/profile; do
    expect "/api/v1/$route" "/api/v1/$route ggyaal.com https [] ggyaal.com 443 test=fake fake"
done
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
