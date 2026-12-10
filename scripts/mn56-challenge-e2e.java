import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.Signature;
import java.security.spec.RSAPrivateKeySpec;
import java.time.Instant;
import java.util.Base64;
import java.util.Scanner;
import java.util.UUID;

/** Mints the isolated MN56 Challenge admin credential from the Auth fixture key. */
class ChallengeAdminToken {
    public static void main(String[] args) throws Exception {
        var actor = UUID.fromString(args[0]);
        var session = UUID.fromString(args[1]);
        var decoder = Base64.getUrlDecoder();
        var encoder = Base64.getUrlEncoder().withoutPadding();
        try (var input = new Scanner(System.in, StandardCharsets.UTF_8)) {
            var modulus = new BigInteger(1, decoder.decode(input.nextLine()));
            var exponent = new BigInteger(1, decoder.decode(input.nextLine()));
            var key = KeyFactory.getInstance("RSA").generatePrivate(new RSAPrivateKeySpec(modulus, exponent));
            var now = Instant.now().getEpochSecond();
            var header = """
                {"alg":"RS256","typ":"at+jwt","kid":"auth-service"}
                """;
            var claims = """
                {"iss":"https://auth-service:8443","sub":"%s","sid":"%s","client_id":"web-bff",
                 "aud":["challenge-service"],"roles":["ADMIN"],"amr":["pwd","mfa"],
                 "scope":"challenge:manage","iat":%d,"exp":%d}
                """.formatted(actor, session, now, now + 600);
            var signingInput = encoder.encodeToString(header.getBytes(StandardCharsets.UTF_8))
                + "." + encoder.encodeToString(claims.getBytes(StandardCharsets.UTF_8));
            var signature = Signature.getInstance("SHA256withRSA");
            signature.initSign(key);
            signature.update(signingInput.getBytes(StandardCharsets.US_ASCII));
            System.out.println("Authorization: Bearer " + signingInput + "." + encoder.encodeToString(signature.sign()));
        }
    }
}
