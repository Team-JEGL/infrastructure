#!/usr/bin/env bash
# Synthetic secrets for scripts/launch-check.sh. CI only: installs files with the owners and modes
# of config/launch/secrets.tsv through sudo. Every value is random and lives for one run.
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true ]] || { echo 'Fixtures are created in GitHub Actions only.' >&2; exit 2; }
work=${1:?Supply a temporary directory}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mkdir "$work"/{src,secrets,mail,kafka-config,kafka-secrets}
cd "$work/src"

openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=launch-check-ca -keyout ca.key -out ca.crt 2>/dev/null
issue() { # FILE HOST
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$1.key" -out "$1.csr" 2>/dev/null
  openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -days 2 \
    -extfile <(echo "subjectAltName=DNS:$2") -out "$1.crt" 2>/dev/null
}
issue postgres postgres
issue redis redis
issue kafka kafka
issue kafka-controller kafka
issue auth auth.ggyaal.com
issue user user-service.internal
issue notification notification-service.internal
issue web-bff web-bff.internal
issue client-jwks client-jwks.internal
issue mail api.resend.com
issue wrong wrong.internal
# Client certificates for web-bff and Auth come from their own CA. `rogue` has the same name from another CA.
for name in bff-client-ca rogue-ca; do
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$name" -keyout "$name.key" -out "$name.crt" 2>/dev/null
done
client() { # FILE CA NAME
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$3" -keyout "$1.key" -out "$1.csr" 2>/dev/null
  openssl x509 -req -in "$1.csr" -CA "$2.crt" -CAkey "$2.key" -days 2 \
    -extfile <(echo extendedKeyUsage=clientAuth) -out "$1.crt" 2>/dev/null
}
client edge-client bff-client-ca nginx
client rogue rogue-ca nginx
for name in auth-client web-bff-probe user-client notification-client; do
  client "$name" bff-client-ca "$name"
  openssl pkcs12 -export -inkey "$name.key" -in "$name.crt" -passout pass:changeit -out "$name.p12"
done
# Not a tunnel token. The real cloudflared must refuse it.
openssl rand -hex 32 >tunnel.token

for name in postgres auth user notification web-bff kafka-admin kafka-health kafka-auth kafka-user kafka-notification; do
  openssl rand -hex 32 >"$name.password"
done
openssl rand -base64 32 >auth-outbox.secret
openssl rand -base64 32 >notification-payload.secret
openssl rand -hex 32 >user-cursor.secret
echo "check_$(openssl rand -hex 16)" >resend.secret
bash "$root/scripts/launch-redis-acl.sh" redis.acl <web-bff.password

login_module() { # USER PASSWORD_FILE
  printf 'org.apache.kafka.common.security.plain.PlainLoginModule required username="%s" password="%s"' "$1" "$(cat "$2")"
}
for name in auth user notification; do
  echo "$(login_module "$name-service" "kafka-$name.password");" >"$name.jaas"
done

node - <<'JS'
const { generateKeyPairSync } = require("node:crypto");
const { writeFileSync } = require("node:fs");
for (const [file, kid] of [["auth-signing", "auth-service"], ["auth-notification", "svc-auth-service"], ["web-bff-signing", "web-bff"]]) {
  const jwk = generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ format: "jwk" });
  writeFileSync(`${file}.jwk`, JSON.stringify({ ...jwk, kid, alg: "RS256", use: "sig" }), { mode: 0o600 });
}
JS
python3 "$root/scripts/launch-jwks.py" generate "$work/src"

while IFS=$'\t' read -r file owner group mode _; do
  [[ $file == '#'* ]] || sudo install -o "$owner" -g "$group" -m "$mode" "$file" "$work/secrets/$file" </dev/null
done <"$root/config/launch/secrets.tsv"

# Broker settings that compose.production.yaml leaves to the operator.
{
  cat <<'PROPERTIES'
sasl.enabled.mechanisms=PLAIN
sasl.mechanism.inter.broker.protocol=PLAIN
listener.name.broker.ssl.keystore.type=PEM
listener.name.broker.ssl.keystore.location=/etc/kafka/secrets/broker.pem
listener.name.controller.ssl.keystore.type=PEM
listener.name.controller.ssl.keystore.location=/etc/kafka/secrets/controller.pem
listener.name.controller.ssl.truststore.type=PEM
listener.name.controller.ssl.truststore.location=/etc/kafka/secrets/ca.crt
listener.name.controller.ssl.client.auth=required
ssl.truststore.type=PEM
ssl.truststore.location=/etc/kafka/secrets/ca.crt
super.users=User:admin;User:CN=kafka
PROPERTIES
  printf 'listener.name.broker.plain.sasl.jaas.config=%s' "$(login_module admin kafka-admin.password)"
  printf ' user_%s="%s"' admin "$(cat kafka-admin.password)" health "$(cat kafka-health.password)" \
    auth-service "$(cat kafka-auth.password)" user-service "$(cat kafka-user.password)" \
    notification-service "$(cat kafka-notification.password)"
  echo ';'
} >"$work/kafka-config/server.properties"
cat kafka.key kafka.crt >"$work/kafka-secrets/broker.pem"
cat kafka-controller.key kafka-controller.crt >"$work/kafka-secrets/controller.pem"
cp ca.crt "$work/kafka-secrets/"
for name in admin health; do
  cat >"$work/kafka-secrets/$name.properties" <<PROPERTIES
security.protocol=SASL_SSL
sasl.mechanism=PLAIN
sasl.jaas.config=$(login_module "$name" "kafka-$name.password");
ssl.truststore.type=PEM
ssl.truststore.location=/etc/kafka/secrets/ca.crt
PROPERTIES
done

for name in mail wrong; do
  openssl pkcs12 -export -inkey "$name.key" -in "$name.crt" -passout pass:receiver -out "$name.p12"
done
cp mail.p12 "$work/mail/tls.p12"
cp resend.secret "$work/mail/api-key"
javac --release 21 -d "$work/mail" "$root/scripts/launch-mail-receiver.java"
# The parent directory stays private to this user. Containers read these mounts under other IDs.
chmod 0755 "$work"/{mail,kafka-config,kafka-secrets}
chmod 0444 "$work"/{mail,kafka-secrets}/*
# The image copies this file with its mode and then appends to the copy, so the owner needs write.
chmod 0644 "$work/kafka-config/server.properties"
