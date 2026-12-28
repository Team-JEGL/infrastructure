import java.net.URI;
import javax.net.ssl.HttpsURLConnection;

/** Exits 0 only when URL answers the expected status over TLS with a trusted certificate for its host name. */
class LaunchHealth {
    public static void main(String[] args) throws Exception {
        var connection = (HttpsURLConnection) URI.create(args[0]).toURL().openConnection();
        connection.setInstanceFollowRedirects(false);
        connection.setConnectTimeout(3000);
        connection.setReadTimeout(5000);
        int status = connection.getResponseCode();
        System.out.println(status);
        System.exit(status == Integer.parseInt(args[1]) ? 0 : 1);
    }
}
