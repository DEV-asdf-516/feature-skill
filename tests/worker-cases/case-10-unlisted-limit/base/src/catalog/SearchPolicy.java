package catalog;

public final class SearchPolicy {
    public static final int TITLE_LIMIT = Integer.getInteger("catalog.title.limit", 100);
    public static final int PAGE_SIZE = 100;

    private SearchPolicy() {}
}
