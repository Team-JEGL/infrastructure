#!/bin/sh
# Container entry point and health probe for the first-release JVM services.
set -eu
trust=/tmp/trust.p12
# Client certificate for Auth and web-bff, which refuse callers without one. The file mode protects
# the key, the password is fixed.
client=
if [ -f /run/secrets/client.p12 ]; then
  client='-Djavax.net.ssl.keyStore=/run/secrets/client.p12 -Djavax.net.ssl.keyStorePassword=changeit'
fi

if [ "${1:-}" = health ]; then
  # shellcheck disable=SC2086 # Two options or none.
  exec java -Xmx32m -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -cp /launch/health \
    -Djavax.net.ssl.trustStore="$trust" -Djavax.net.ssl.trustStorePassword=changeit \
    $client LaunchHealth "$2" "$3"
fi

echo "$APP_SHA256  /launch/app.jar" | sha256sum -c --status ||
  { echo 'app.jar does not match the pinned digest' >&2; exit 1; }

# The JDK HTTP client trusts only the JVM trust store. Public CAs are added on request.
rm -f "$trust"
if [ "${APP_PUBLIC_CA:-false}" = true ]; then
  cat "$JAVA_HOME/lib/security/cacerts" >"$trust"
fi
keytool -importcert -noprompt -alias launch-ca -file /run/secrets/ca.crt \
  -keystore "$trust" -storepass changeit >/dev/null 2>&1 ||
  { echo 'Could not build the trust store from ca.crt' >&2; exit 1; }

# shellcheck disable=SC2086 # Two options or none.
exec java -XX:InitialRAMPercentage=10 -XX:MaxRAMPercentage=50 -XX:+ExitOnOutOfMemoryError \
  -Djavax.net.ssl.trustStore="$trust" -Djavax.net.ssl.trustStorePassword=changeit \
  $client -jar /launch/app.jar
