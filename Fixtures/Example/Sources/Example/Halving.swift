public enum Halving {
    public static func half(_ value: Int, roundingUp: Bool) -> Int {
        if roundingUp {
            return (value + 1) / 2
        }
        return value / 2
    }
}
