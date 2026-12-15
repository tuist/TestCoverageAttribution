public enum Work {
    public static func free() -> Int { 1 }
    public static func outer() -> Int { 2 }
    public static func inner() -> Int { 3 }
    public static func parameterized(_ n: Int) -> Int { n * 10 }
    public static func listed() -> Int { 4 }
    public static func unskippable() -> Int { 5 }
    public static func xctest() -> Int { 6 }
}
