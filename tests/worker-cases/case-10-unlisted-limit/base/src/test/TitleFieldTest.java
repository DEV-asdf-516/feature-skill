package test;

import picker.TitleField;

public final class TitleFieldTest {
    public static void main(String[] args) {
        int limit = new TitleField().maxLength();
        if (limit <= 0 || (args.length > 0 && limit != Integer.parseInt(args[0]))) {
            throw new AssertionError("Unexpected title limit: " + limit);
        }
    }
}
