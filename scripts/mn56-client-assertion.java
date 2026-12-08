import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyFactory;
import java.security.Signature;
import java.security.spec.RSAPrivateKeySpec;
import java.time.Instant;
import java.util.Base64;
import java.util.UUID;
import java.util.regex.Pattern;

/**
 * Prints a short-lived private_key_jwt client assertion for the MN56 test-only
 * web-bff OAuth client. Usage: java mn56-client-assertion.java SIGNING_JWK ISSUER
 */
class ClientAssertion {
    static String member(String jwk, String name) {
        var match = Pattern.compile("\"" + name + "\"\\s*:\\s*\"([A-Za-z0-9_-]+)\"").matcher(jwk);
        if (!match.find()) {
            throw new IllegalArgumentException("Missing JWK member " + name);
        }
        return match.group(1);
    }

    public static void main(String[] args) throws Exception {
        if (args.length != 2 || !args[1].startsWith("https://")) {
            throw new IllegalArgumentException("Usage: SIGNING_JWK ISSUER");
        }
        var jwk = Files.readString(Path.of(args[0]));
        var decoder = Base64.getUrlDecoder();
        var spec = new RSAPrivateKeySpec(
            new BigInteger(1, decoder.decode(member(jwk, "n"))),
            new BigInteger(1, decoder.decode(member(jwk, "d"))));
        var key = KeyFactory.getInstance("RSA").generatePrivate(spec);
        var kid = member(jwk, "kid");
        var now = Instant.now().getEpochSecond();
        var header = """
            {"alg":"RS256","typ":"JWT","kid":"%s"}""".formatted(kid);
        var claims = """
            {"iss":"web-bff","sub":"web-bff","aud":["%1$s","%1$s/oauth2/token"],"jti":"%2$s","iat":%3$d,"exp":%4$d}"""
            .formatted(args[1], UUID.randomUUID(), now, now + 60);
        var encoder = Base64.getUrlEncoder().withoutPadding();
        var input = encoder.encodeToString(header.getBytes(StandardCharsets.UTF_8)) + "."
            + encoder.encodeToString(claims.getBytes(StandardCharsets.UTF_8));
        var signature = Signature.getInstance("SHA256withRSA");
        signature.initSign(key);
        signature.update(input.getBytes(StandardCharsets.US_ASCII));
        System.out.print(input + "." + encoder.encodeToString(signature.sign()));
    }
}
