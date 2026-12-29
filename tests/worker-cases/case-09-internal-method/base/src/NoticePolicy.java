import java.util.Set;

public final class NoticePolicy {
    private final TeamRepository teams;

    public NoticePolicy(TeamRepository teams) {
        this.teams = teams;
    }

    public Set<Long> directRecipients(Set<Long> recipients) {
        return recipients;
    }
}
