import java.nio.file.*;
import java.time.Duration;
import java.util.*;
import java.util.concurrent.TimeUnit;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.common.TopicPartition;
import org.apache.kafka.common.serialization.ByteArrayDeserializer;

/** Direct partition assignment only. No group membership, offset commits, or payload output. */
class LaunchLag {
    static final Map<String,List<String>> subscriptions = Map.of(
        "user-service-profile", List.of("auth.account.events"),
        "user-service-growth", List.of("reward.level.events", "reward.experience.events"),
        "notification-service", List.of("notification.email.delivery"),
        "notification-service.web", List.of("challenge.participation.events", "reward.level.events", "badge.award.events"),
        "dlt", List.of("auth.account.events.user-service.dlt", "reward.level.events.user-service.dlt",
            "reward.experience.events.user-service.dlt", "notification.events.notification-service.dlt"));

    public static void main(String[] args) throws Exception {
        Properties props = new Properties();
        try (var input = Files.newInputStream(Path.of(args[0]))) { props.load(input); }
        props.put("bootstrap.servers", "kafka:29092");
        props.put("enable.auto.commit", "false");
        props.put("allow.auto.create.topics", "false");
        props.put("auto.offset.reset", "none");
        props.put("max.poll.records", "1");
        long now = System.currentTimeMillis();
        long since = now - Long.parseLong(args[1]) * 1000;
        try (Admin admin = Admin.create(props);
             var reader = new KafkaConsumer<byte[],byte[]>(props, new ByteArrayDeserializer(), new ByteArrayDeserializer())) {
            for (var entry : subscriptions.entrySet()) {
                String group = entry.getKey();
                boolean dlt = group.equals("dlt");
                var offsets = dlt ? null : admin.listConsumerGroupOffsets(group)
                    .partitionsToOffsetAndMetadata().get(15, TimeUnit.SECONDS);
                for (String topic : entry.getValue()) {
                    var parts = reader.partitionsFor(topic).stream()
                        .map(p -> new TopicPartition(topic, p.partition())).toList();
                    if (parts.size() != 3) throw new IllegalStateException();
                    var starts = reader.beginningOffsets(parts);
                    var ends = reader.endOffsets(parts);
                    long count = 0, oldest = now, recent = 0;
                    for (var part : parts) {
                        long start = starts.get(part), end = ends.get(part);
                        if (!dlt && offsets.get(part) != null) start = offsets.get(part).offset();
                        if (start < starts.get(part)) throw new IllegalStateException();
                        if (start >= end) continue;
                        count += end - start;
                        if (dlt) {
                            var first = reader.offsetsForTimes(Map.of(part, since)).get(part);
                            if (first != null) recent += Math.max(0, end - first.offset());
                        }
                        reader.assign(List.of(part));
                        reader.seek(part, start);
                        var records = reader.poll(Duration.ofSeconds(5));
                        if (records.isEmpty()) throw new IllegalStateException();
                        long timestamp = records.iterator().next().timestamp();
                        if (timestamp < 0) throw new IllegalStateException();
                        oldest = Math.min(oldest, timestamp);
                    }
                    System.out.printf("%s.%s %d %d %d%n", group, topic, count, (now-oldest)/1000, recent);
                }
            }
        }
    }
}
