public enum Comparison {
    public static func larger(_ lhs: Int, _ rhs: Int) -> Int {
        if lhs > rhs {
            return lhs
        }
        return rhs
    }
}
