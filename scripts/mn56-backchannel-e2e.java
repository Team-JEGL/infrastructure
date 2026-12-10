import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpsConfigurator;
import com.sun.net.httpserver.HttpsServer;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.URI;
import java.net.URLDecoder;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.security.KeyStore;
import java.time.Duration;
import java.util.Base64;
import java.util.regex.Pattern;
import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;

// MN56-only TLS relay. The real BFF validates the token and performs revocation.
class Mn56BackchannelRelay {
    private static final String PATH = "/api/v1/auth/backchannel-logout";
    private static final String FORM = "application/x-www-form-urlencoded";
    private static final int MAX_BODY = 16 * 1024;
    private static final Path CAPTURE = Path.of("/capture");
    private static final Pattern SID = Pattern.compile(
            "\"sid\"\\s*:\\s*\"([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\"");

    public static void main(String[] args) throws Exception {
        Path fixtures = Path.of("/fixtures");
        char[] password = Files.readString(fixtures.resolve("tls.password")).strip().toCharArray();
        KeyStore keys = KeyStore.getInstance(fixtures.resolve("tls.p12").toFile(), password);
        KeyManagerFactory managers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
        managers.init(keys, password);
        SSLContext tls = SSLContext.getInstance("TLS");
        tls.init(managers.getKeyManagers(), null, null);

        HttpClient bff = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(2)).build();
        HttpsServer server = HttpsServer.create(new InetSocketAddress(8443), 8);
        server.setHttpsConfigurator(new HttpsConfigurator(tls));
        server.createContext(PATH, exchange -> {
            try (exchange) {
                int status;
                try {
                    status = forward(exchange, bff);
                } catch (IOException | IllegalArgumentException failure) {
                    status = 502;
                } catch (InterruptedException failure) {
                    Thread.currentThread().interrupt();
                    status = 502;
                }
                exchange.sendResponseHeaders(status, -1);
            }
        });
        server.start();
    }

    private static int forward(HttpExchange exchange, HttpClient bff) throws IOException, InterruptedException {
        if (!exchange.getRequestURI().getPath().equals(PATH)) return 404;
        if (!exchange.getRequestMethod().equals("POST")) return 405;
        String contentType = exchange.getRequestHeaders().getFirst("Content-Type");
        if (contentType == null || !contentType.split(";", 2)[0].strip().equalsIgnoreCase(FORM)) return 415;
        byte[] body = exchange.getRequestBody().readNBytes(MAX_BODY + 1);
        if (body.length > MAX_BODY) return 413;

        HttpRequest request = HttpRequest.newBuilder(URI.create("http://web-bff:8080" + PATH))
                .timeout(Duration.ofSeconds(3))
                .header("Content-Type", contentType)
                .POST(HttpRequest.BodyPublishers.ofByteArray(body))
                .build();
        int status = bff.send(request, HttpResponse.BodyHandlers.discarding()).statusCode();
        if (status == 200) capture(body);
        return status;
    }

    // Only retain a delivery explicitly armed by the runner. Never print its token.
    private static void capture(byte[] body) throws IOException {
        String form = new String(body, StandardCharsets.UTF_8);
        if (!form.startsWith("logout_token=") || form.contains("&")) return;
        String token = URLDecoder.decode(form.substring("logout_token=".length()), StandardCharsets.UTF_8);
        String[] parts = token.split("\\.");
        if (parts.length != 3) return;
        String claims = new String(Base64.getUrlDecoder().decode(parts[1]), StandardCharsets.UTF_8);
        var sid = SID.matcher(claims);
        if (!sid.find()) return;

        Path armed = CAPTURE.resolve(sid.group(1));
        Path captured = armed.resolve("delivery.form");
        if (!Files.isDirectory(armed) || Files.exists(captured)) return;
        Path temporary = null;
        try {
            temporary = Files.createTempFile(armed, "delivery-", ".tmp");
            Files.write(temporary, body, StandardOpenOption.WRITE);
            Files.move(temporary, captured, StandardCopyOption.ATOMIC_MOVE);
        } catch (NoSuchFileException ignored) {
            // Cleanup withdrew the SID directory while the BFF request was in flight.
        } finally {
            if (temporary != null) Files.deleteIfExists(temporary);
        }
    }
}
