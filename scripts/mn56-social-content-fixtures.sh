#!/usr/bin/env bash
set -euo pipefail
umask 077

jars=${1:?Supply the bootJar directory}
state=${2:?Supply the MN56 fixture directory}
mode=${3:?Supply the user or admin fixture mode}
cd "$state"

user_scopes=social.relationship:read,social.relationship:write,content.catalog:read,content.catalog:write
# Viewing records (aud activity-service) are user-delegated. Only this overlay grants them: they are
# not part of the first public release, and the base stack's pinned Auth does not define them.
user_scopes+=,activity.record:read,activity.record:write
auth_scopes=$user_scopes
case $mode in
  user) ;;
  admin)
    auth_scopes+=,content.review:manage,content.category:manage
    mfa_key=$(openssl rand -base64 32)
    printf 'auth.mfa.encryption-key=%s\n' "$mfa_key" >>auth-service/application.properties
    ;;
  *) exit 2 ;;
esac
sed -i "/^auth\.oauth\.clients\[0\]\.user-scopes=/s/\$/,$auth_scopes/" auth-service/application.properties
sed -i "/^bff\.scopes=/s/\$/,$user_scopes/" web-bff/application.properties
cat >>web-bff/application.properties <<'PROPERTIES'
bff.social-service-base-url=http://social-service:8080
bff.content-service-base-url=http://content-service:8080
PROPERTIES

for name in social content; do
  service=$name-service
  mkdir "$service"
  cp -- "$jars/$service.jar" "$service/app.jar"
  password=$(openssl rand -hex 32)
  cat >>social-content.sql <<SQL
CREATE ROLE ${name}_service LOGIN PASSWORD '$password';
CREATE DATABASE ${name}_db;
REVOKE CONNECT ON DATABASE ${name}_db FROM PUBLIC;
GRANT CONNECT ON DATABASE ${name}_db TO ${name}_service;
\connect ${name}_db
GRANT USAGE, CREATE ON SCHEMA public TO ${name}_service;
SQL
  cat >"$service/application.properties" <<PROPERTIES
spring.datasource.url=jdbc:postgresql://postgres:5432/${name}_db
spring.datasource.username=${name}_service
spring.datasource.password=$password
spring.kafka.bootstrap-servers=kafka:29092
$name.security.issuer=https://auth-service:8443
$name.security.jwk-set-uri=https://auth-service:8443/oauth2/jwks
PROPERTIES
done
# The PostgreSQL container reads this through a bind mount. The host state root is 0700.
chmod 0444 social-content.sql

# Only Content holds the private key. Auth fetches the public half over the fixture network.
node <<'JS'
const { generateKeyPairSync } = require('node:crypto');
const fs = require('node:fs');
const { publicKey, privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
const jwk = key => ({ ...key.export({ format: 'jwk' }), kid: 'svc-content', alg: 'RS256', use: 'sig' });
fs.writeFileSync('oauth-client/content.json', JSON.stringify({ keys: [jwk(publicKey)] }));
fs.appendFileSync('content-service/application.properties',
  'content.social.client-secret=' + JSON.stringify(jwk(privateKey)) + '\n');
JS
chmod 0644 oauth-client/content.json
cat >>auth-service/application.properties <<'PROPERTIES'
auth.oauth.clients[2].id=svc-content
auth.oauth.clients[2].jwks-uri=http://oauth-client-jwks/content.json
auth.oauth.clients[2].service-scopes=social.relationship.internal:read
# Declaration only: this stack does not run activity-service, so no svc-activity key is generated or
# published and Auth rejects every client assertion. Auth fixes the audience to social-service.
auth.oauth.clients[3].id=svc-activity
auth.oauth.clients[3].jwks-uri=http://oauth-client-jwks/activity.json
auth.oauth.clients[3].service-scopes=social.relationship.internal:read
PROPERTIES
cat >>content-service/application.properties <<'PROPERTIES'
content.social.base-url=http://social-service:8080
content.social.token-url=https://auth-service:8443/oauth2/token
content.social.client-id=svc-content
content.social.budget-ms=500
content.social.max-concurrent=32
content.review.padding-ms=750
PROPERTIES
