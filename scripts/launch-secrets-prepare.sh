#!/usr/bin/env bash
# Offline staging only. No sudo, service changes or network calls.
set +x
set -euo pipefail
umask 077
[[ $# == 1 || $# == 2 ]] || { echo 'Usage: launch-secrets-prepare.sh NEW_DIRECTORY [PRIVATE_INPUT_DIRECTORY]' >&2; exit 2; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
input=
if [[ $# == 2 ]]; then
  [[ -d $2 && ! -L $2 && $(stat -c %a -- "$2") == 700 && -O $2 ]]
  input=$(realpath -- "$2")
fi
mkdir -m 700 -- "$1"
work=$(realpath -- "$1")
trap 'echo "Preparation incomplete. Do not use this directory." >&2' ERR
mkdir "$work"/{src,secrets,kafka-config,kafka-secrets}
cd "$work/src"

openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj /CN=launch-ca -keyout ca.key -out ca.crt 2>/dev/null
issue() { # FILE HOST
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$1.key" -out "$1.csr" 2>/dev/null
  openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -days 365 \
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
for name in bff-client-ca; do
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=$name" -keyout "$name.key" -out "$name.crt" 2>/dev/null
done
client() { # FILE CA NAME
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$3" -keyout "$1.key" -out "$1.csr" 2>/dev/null
  openssl x509 -req -in "$1.csr" -CA "$2.crt" -CAkey "$2.key" -days 365 \
    -extfile <(echo extendedKeyUsage=clientAuth) -out "$1.crt" 2>/dev/null
}
client edge-client bff-client-ca nginx
for name in auth-client web-bff-probe user-client notification-client; do
  client "$name" bff-client-ca "$name"
  openssl pkcs12 -export -inkey "$name.key" -in "$name.crt" -passout pass:changeit -out "$name.p12"
done

for name in postgres auth user notification web-bff kafka-admin kafka-health kafka-auth kafka-user kafka-notification; do
  openssl rand -hex 32 >"$name.password"
done
openssl rand -base64 32 >auth-outbox.secret
openssl rand -base64 32 >notification-payload.secret
openssl rand -hex 32 >user-cursor.secret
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

while IFS=$'\t' read -r file _; do
  case "$file" in
    '#'* ) continue ;;
    resend.secret|tunnel.token)
      if [[ -z $input || ( ! -e $input/$file && ! -L $input/$file ) ]]; then
        echo "Pending external input: $file"
        continue
      fi
      src=$input/$file
      [[ -f $src && ! -L $src && -O $src && -s $src && $(stat -c %a -- "$src") =~ ^[46]00$ ]]
      LC_ALL=C awk 'NR != 1 || !/^[!-~]+$/ {exit 1}' "$src"
      ;;
    *) src=$work/src/$file ;;
  esac
  [[ -s $src ]]
  cat -- "$src" >"$work/secrets/$file"
done <"$root/config/launch/secrets.tsv"
python3 "$root/scripts/launch-jwks.py" check "$work/secrets"
echo 'Staged only. Check pending inputs and service file ownership before use.'
