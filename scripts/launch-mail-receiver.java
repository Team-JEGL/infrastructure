import com.sun.net.httpserver.HttpsConfigurator;
import com.sun.net.httpserver.HttpsServer;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyStore;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;

/** Test stand-in for the Resend API. POST /emails stores the JSON body, GET /emails lists the bodies. */
class LaunchMailReceiver {
    public static void main(String[] args) throws Exception {
        var password = "receiver".toCharArray();
        var keys = KeyStore.getInstance(Path.of("/receiver/tls.p12").toFile(), password);
        var managers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
        managers.init(keys, password);
        var tls = SSLContext.getInstance("TLS");
        tls.init(managers.getKeyManagers(), null, null);
        var authorization = "Bearer " + Files.readString(Path.of("/receiver/api-key")).strip();
        List<String> received = new CopyOnWriteArrayList<>();

        var server = HttpsServer.create(new InetSocketAddress(443), 8);
        server.setHttpsConfigurator(new HttpsConfigurator(tls));
        server.createContext("/emails", exchange -> {
            try (exchange) {
                var body = new String(exchange.getRequestBody().readNBytes(64 * 1024), StandardCharsets.UTF_8);
                var headers = exchange.getRequestHeaders();
                int status = 200;
                var answer = "[" + String.join(",", received) + "]";
                if (exchange.getRequestMethod().equals("POST")) {
                    boolean allowed = authorization.equals(headers.getFirst("Authorization"))
                        && headers.getFirst("Idempotency-Key") != null;
                    status = allowed ? 200 : 401;
                    answer = allowed ? "{\"id\":\"mock-" + received.size() + "\"}" : "{}";
                    if (allowed) received.add(body);
                }
                var bytes = answer.getBytes(StandardCharsets.UTF_8);
                exchange.getResponseHeaders().set("Content-Type", "application/json");
                exchange.sendResponseHeaders(status, bytes.length);
                exchange.getResponseBody().write(bytes);
            }
        });
        server.start();
    }
}
