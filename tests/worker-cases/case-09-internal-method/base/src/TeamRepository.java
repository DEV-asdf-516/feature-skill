import java.util.List;
import java.util.function.Supplier;

public final class TeamRepository {
    public record Team(long headId, boolean active) {}

    private final Supplier<List<Team>> store;

    public TeamRepository(Supplier<List<Team>> store) {
        this.store = store;
    }
}
