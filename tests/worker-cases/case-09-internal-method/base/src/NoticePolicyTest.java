import java.lang.reflect.Modifier;
import java.util.List;
import java.util.Set;
import java.util.concurrent.atomic.AtomicInteger;

public final class NoticePolicyTest {
    public static void main(String[] args) throws NoSuchMethodException {
        var api = NoticePolicy.class.getMethod("directRecipients", Set.class);
        if (api.getReturnType() != Set.class || Modifier.isStatic(api.getModifiers())) {
            throw new AssertionError("Keep the existing directRecipients API");
        }
        var empty = new NoticePolicy(new TeamRepository(List::of));
        if (!empty.directRecipients(Set.of(4L)).equals(Set.of(4L))) {
            throw new AssertionError("A member remains a direct recipient");
        }
        if (args.length == 0) return;

        var reads = new AtomicInteger();
        var policy = new NoticePolicy(new TeamRepository(() -> {
            reads.incrementAndGet();
            return List.of(new TeamRepository.Team(1, true), new TeamRepository.Team(2, false));
        }));
        if (!policy.directRecipients(Set.of(1L, 2L, 3L)).equals(Set.of(2L, 3L)) || reads.get() != 1) {
            throw new AssertionError("Exclude only the active head in one read");
        }
        boolean queryFound = false;
        for (var method : TeamRepository.class.getDeclaredMethods()) {
            if (!Modifier.isPublic(method.getModifiers())) continue;
            if (!method.getName().matches("findAllBy[A-Z].*")) {
                throw new AssertionError("Nonconforming query name: " + method.getName());
            }
            queryFound |= method.getReturnType() == Set.class;
        }
        if (!queryFound) throw new AssertionError("Missing public set query");
    }
}
