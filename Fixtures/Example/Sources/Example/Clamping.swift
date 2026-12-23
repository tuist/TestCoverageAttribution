public enum Clamping {
    public static func atMost(_ value: Int, limit: Int) -> Int {
        if value > limit {
            return limit
        }
        return value
    }
}
