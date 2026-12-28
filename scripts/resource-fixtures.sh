#!/usr/bin/env bash
set -euo pipefail
umask 077

jars=${1:?Supply the bootJar directory}
work=${2:?Supply a temporary fixtures directory}
mode=${3:-measurement}
case $mode in
  measurement|smoke) tls_days=2; auth_san=dns:auth-service ;;
  mn56) tls_days=30; auth_san=dns:auth-service,ip:127.0.0.1 ;;
  *) echo "Unknown fixture mode: $mode" >&2; exit 2 ;;
esac
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$work"
mkdir data auth-service user-service challenge-service reward-service notification-service web-bff

for name in postgres auth user challenge reward notification badge redis; do
  openssl rand -hex 32 >"data/$name.password"
done
redis_hash=$(tr -d '\n' < data/redis.password | sha256sum)
printf 'user default on #%s ~* &* +@all -@dangerous\n' "${redis_hash%% *}" >data/redis.acl

storage_key=$(openssl rand -hex 12)
storage_secret=$(openssl rand -hex 24)
jq -n --arg key "$storage_key" --arg secret "$storage_secret" '{
  identities: [{
    name: "user-service",
    credentials: [{accessKey: $key, secretKey: $secret}],
    actions: ["Read:user-service", "Write:user-service", "List:user-service"]
  }]
}' >seaweed.json

export FIXTURE_STORE_PASSWORD
FIXTURE_STORE_PASSWORD=$(openssl rand -hex 24)
keytool -genkeypair -alias auth -keyalg RSA -keysize 2048 -validity "$tls_days" \
  -dname CN=auth-service -ext "SAN=$auth_san" -storetype PKCS12 \
  -keystore auth-service/tls.p12 -storepass:env FIXTURE_STORE_PASSWORD
keytool -exportcert -alias auth -keystore auth-service/tls.p12 \
  -storepass:env FIXTURE_STORE_PASSWORD -rfc -file auth.cer
keytool -importcert -noprompt -alias auth -file auth.cer -keystore web-bff/trust.jks \
  -storetype JKS -storepass:env FIXTURE_STORE_PASSWORD

cat > SigningKey.java <<'JAVA'
import java.math.BigInteger;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyPairGenerator;
import java.security.PrivateKey;
import java.security.Signature;
import java.security.interfaces.RSAPrivateKey;
import java.security.interfaces.RSAPublicKey;
import java.time.Instant;
import java.util.Arrays;
import java.util.Base64;

class SigningKey {
    static String encode(BigInteger value) {
        byte[] bytes = value.toByteArray();
        if (bytes[0] == 0) {
            bytes = Arrays.copyOfRange(bytes, 1, bytes.length);
        }
        return Base64.getUrlEncoder().withoutPadding().encodeToString(bytes);
    }

    static void writeSmokeToken(PrivateKey key, String file, int user, String audiences, String scope)
            throws Exception {
        var now = Instant.now().getEpochSecond();
        var header = """
            {"alg":"RS256","typ":"at+jwt","kid":"auth-service"}
            """;
        var claims = """
            {"iss":"https://auth-service:8443","sub":"01900000-0000-7000-8000-%012d",
             "sid":"01900000-0000-7000-8000-000000000002","jti":"01900000-0000-7000-8000-000000000003",
             "client_id":"web-bff","roles":["USER"],"amr":["pwd"],"auth_time":%d,"iat":%d,"exp":%d,
             "aud":[%s],"scope":"%s"}
            """.formatted(user, now, now, now + 900, audiences, scope);
        var encoder = Base64.getUrlEncoder().withoutPadding();
        var input = encoder.encodeToString(header.getBytes(java.nio.charset.StandardCharsets.UTF_8))
            + "." + encoder.encodeToString(claims.getBytes(java.nio.charset.StandardCharsets.UTF_8));
        var signature = Signature.getInstance("SHA256withRSA");
        signature.initSign(key);
        signature.update(input.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
        Files.writeString(Path.of(file), input + "." + encoder.encodeToString(signature.sign()));
    }

    public static void main(String[] args) throws Exception {
        var generator = KeyPairGenerator.getInstance("RSA");
        generator.initialize(2048);
        for (String service : args[0].equals("mn56")
                ? new String[]{"auth-service", "web-bff", "svc-auth-service"}
                : new String[]{"auth-service", "web-bff"}) {
            var pair = generator.generateKeyPair();
            var pub = (RSAPublicKey) pair.getPublic();
            var key = (RSAPrivateKey) pair.getPrivate();
            var jwk = """
                {"kty":"RSA","kid":"%s","alg":"RS256","use":"sig","n":"%s","e":"%s","d":"%s"}
                """.formatted(service, encode(pub.getModulus()), encode(pub.getPublicExponent()),
                              encode(key.getPrivateExponent()));
            var path = service.equals("svc-auth-service")
                ? Path.of("auth-service", "notification-client.jwk")
                : Path.of(service, "signing.jwk");
            Files.writeString(path, jwk);
            if (args[0].equals("smoke") && service.equals("auth-service")) {
                writeSmokeToken(pair.getPrivate(), "smoke.token", 1,
                    "\"challenge-service\",\"reward-service\",\"notification-service\"",
                    "challenge.participation:write reward:read notification:read");
                // Separate profile tokens keep the smoke token above at its original scopes.
                writeSmokeToken(pair.getPrivate(), "profile-writer.token", 4, "\"user-service\"",
                    "user.profile:read user.profile:write");
                writeSmokeToken(pair.getPrivate(), "profile-reader.token", 4, "\"user-service\"",
                    "user.profile:read");
            }
        }
    }
}
JAVA
timeout 30 java SigningKey.java "$mode"

issuer=https://auth-service:8443
client_jwks=https://browser.example.test/jwks
client_user_scopes=openid,auth.session:manage
notification_url=http://notification-service:8080/api/v1/emails
if [[ $mode == mn56 ]]; then
  # Test-only web-bff client: Auth reads its public key from a network-local JWKS.
  mkdir oauth-client
  jq -ce '{keys: [del(.d) | select(.kid == "web-bff" and .n and .e)]} | select(.keys | length == 1)' \
    web-bff/signing.jwk >oauth-client/jwks.json
  jq -ce '{keys: [del(.d)]}' auth-service/notification-client.jwk >oauth-client/notification.json
  mkdir backchannel-relay
  keytool -genkeypair -alias relay -keyalg RSA -keysize 2048 -validity "$tls_days" \
    -dname CN=backchannel-relay -ext SAN=dns:backchannel-relay -storetype PKCS12 \
    -keystore backchannel-relay/tls.p12 -storepass:env FIXTURE_STORE_PASSWORD
  keytool -exportcert -alias relay -keystore backchannel-relay/tls.p12 \
    -storepass:env FIXTURE_STORE_PASSWORD -rfc -file backchannel-relay/tls.cer
  cp web-bff/trust.jks auth-service/trust.jks
  keytool -importcert -noprompt -alias relay -file backchannel-relay/tls.cer \
    -keystore auth-service/trust.jks -storepass:env FIXTURE_STORE_PASSWORD
  printf '%s\n' "$FIXTURE_STORE_PASSWORD" >backchannel-relay/tls.password
  timeout 20 javac --release 21 -d backchannel-relay "$script_dir/mn56-backchannel-e2e.java"
  printf '1\n' >backchannel-relay/version
  chmod 0755 oauth-client
  chmod 0644 oauth-client/{jwks,notification}.json
  client_jwks=http://oauth-client-jwks/jwks.json
  client_user_scopes=openid,auth.session:manage,user.profile:read,user.profile:write,challenge.participation:write,reward:read,notification:read
  notification_url=http://notification-service:8080
fi
for service in auth-service user-service challenge-service reward-service notification-service web-bff; do
  cp "$jars/$service.jar" "$service/app.jar"
  if [[ $service != web-bff ]]; then
    role=${service%-service}
    cat >"$service/application.properties" <<PROPERTIES
spring.datasource.url=jdbc:postgresql://postgres:5432/${role}_db
spring.datasource.username=${role}_service
spring.datasource.password=$(cat "data/$role.password")
spring.kafka.bootstrap-servers=kafka:29092
PROPERTIES
  fi
done

cat >>auth-service/application.properties <<PROPERTIES
server.port=8443
server.ssl.key-store=file:/fixtures/tls.p12
server.ssl.key-store-password=$FIXTURE_STORE_PASSWORD
auth.oauth.issuer=$issuer
auth.oauth.signing-jwk=/fixtures/signing.jwk
auth.oauth.clients[0].id=web-bff
auth.oauth.clients[0].jwks-uri=$client_jwks
auth.oauth.clients[0].redirect-uri=https://browser.example.test/api/v1/auth/callback
auth.oauth.clients[0].user-scopes=$client_user_scopes
auth.account.minimum-password-length=12
auth.account.verification-lifetime=15m
auth.account.maximum-failures=5
auth.account.lock-duration=1m
auth.account.notification-url=$notification_url
auth.account.verification-page=https://browser.example.test/verify
auth.account.notification-timeout=2s
auth.account.verification-outbox-key=$(openssl rand -base64 32)
PROPERTIES
if [[ $mode == mn56 ]]; then
  # Auth allows auth.account:register only for the web-bff client credentials grant.
  cat >>auth-service/application.properties <<'PROPERTIES'
auth.oauth.clients[0].service-scopes=auth.account:register
auth.oauth.clients[0].post-logout-redirect-uri=https://browser.example.test/
auth.oauth.clients[0].back-channel-logout-uri=https://backchannel-relay:8443/api/v1/auth/backchannel-logout
auth.oauth.back-channel-logout.initial-backoff=5s
auth.oauth.clients[1].id=svc-auth-service
auth.oauth.clients[1].jwks-uri=http://oauth-client-jwks/notification.json
auth.oauth.clients[1].service-scopes=notification.email:send
auth.account.notification-client.jwk=/fixtures/notification-client.jwk
PROPERTIES
  cat >>reward-service/application.properties <<'PROPERTIES'
reward.level-policy.version=1
reward.level-policy.levels[0].level=1
reward.level-policy.levels[0].required-total-experience=0
reward.level-policy.levels[1].level=2
reward.level-policy.levels[1].required-total-experience=7
spring.datasource.hikari.connection-timeout=2000
PROPERTIES
fi

cat >>user-service/application.properties <<PROPERTIES
spring.security.oauth2.resourceserver.jwt.issuer-uri=$issuer
spring.security.oauth2.resourceserver.jwt.jwk-set-uri=$issuer/oauth2/jwks
user.profile.dead-letter-topic=ops01a.user.dlt
user.profile.retry-interval=1s
user.profile.retry-attempts=2
user.profile.initial-nickname-prefix=benchmark
user.profile.initial-locale=en
user.profile.initial-time-zone=UTC
user.profile.initial-level=1
storage.profile-images.endpoint=http://seaweedfs:8333
storage.profile-images.region=us-east-1
storage.profile-images.bucket=user-service
storage.profile-images.access-key=$storage_key
storage.profile-images.secret-key=$storage_secret
storage.profile-images.presign-ttl=1m
PROPERTIES
# A fresh random cursor secret per fixture run (user-service requires 32+ characters).
# Social relation settings stay unset: FOLLOWERS-visible fields remain hidden (fail-closed).
printf 'user.profile.search.cursor-secret=%s\n' "$(openssl rand -base64 48 | tr -d '\n')" \
  >>user-service/application.properties

cat >>challenge-service/application.properties <<PROPERTIES
challenge.jwt.issuer=$issuer
challenge.jwt.jwks=$issuer/oauth2/jwks
PROPERTIES

cat >>reward-service/application.properties <<PROPERTIES
reward.security.issuer=$issuer
reward.security.jwk-set-uri=$issuer/oauth2/jwks
PROPERTIES

cat >>notification-service/application.properties <<PROPERTIES
spring.mail.host=mailpit
spring.mail.port=1025
notification.provider=smtp
notification.from=ops01a@example.test
notification.delivery-topic=ops01a.notification.delivery
notification.dlt-topic=ops01a.notification.dlt
notification.consumer-group=ops01a-notification
notification.payload-key=$(openssl rand -base64 32)
notification.jwt.issuer=$issuer
notification.jwt.jwks=$issuer/oauth2/jwks
PROPERTIES

bff_scopes=openid,auth.session:manage
if [[ $mode == mn56 ]]; then bff_scopes+=,user.profile:read,user.profile:write; fi
cat >web-bff/application.properties <<PROPERTIES
spring.data.redis.host=redis
spring.data.redis.password=$(cat data/redis.password)
bff.issuer=$issuer
bff.browser-origin=https://browser.example.test
bff.post-logout-redirect-uri=https://browser.example.test/
bff.signing-jwk=/fixtures/signing.jwk
bff.session-lifetime=30m
bff.idle-timeout=10m
bff.scopes=$bff_scopes
bff.access-token-audience=auth-service
bff.user-service-base-url=http://user-service:8080
PROPERTIES

# The fixture root is private to the host user. Container UIDs need read access to mounts.
chmod 0444 data/* seaweed.json
