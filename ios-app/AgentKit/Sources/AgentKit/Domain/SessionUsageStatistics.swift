import ProviderCore

public struct ReportedTokenTotals: Sendable, Equatable, Codable {
    public private(set) var input: Int?
    public private(set) var output: Int?
    public private(set) var total: Int?

    public private(set) var cached: Int?
    // Only paired measurements contribute to the token-weighted rate.
    private var measuredInput = 0.0
    private var measuredHits = 0.0
    public var cacheHitRate: Double? {
        measuredInput > 0 ? measuredHits / measuredInput : nil
    }

    public init() {}

    mutating func add(_ usage: ModelUsage) {
        let input = usage.promptTokens.flatMap { $0 >= 0 ? $0 : nil }
        let output = usage.completionTokens.flatMap { $0 >= 0 ? $0 : nil }
        let reported = usage.totalTokens.flatMap { $0 >= 0 ? $0 : nil }
        if let hits = usage.cachedTokens, hits >= 0 {
            cached = Self.sum(cached, hits)
            if let input, input > 0, hits <= input {
                measuredHits += Double(hits)
                measuredInput += Double(input)
            }
        }
        self.input = Self.sum(self.input, input)
        self.output = Self.sum(self.output, output)
        let combined = input != nil && output != nil ? Self.sum(input, output) : nil
        total = Self.sum(total, reported ?? combined)
    }

    public mutating func merge(_ other: Self) {
        cached = Self.sum(cached, other.cached)
        measuredHits += other.measuredHits
        measuredInput += other.measuredInput
        input = Self.sum(input, other.input)
        output = Self.sum(output, other.output)
        total = Self.sum(total, other.total)
    }

    private static func sum(_ lhs: Int?, _ rhs: Int?) -> Int? {
        guard let lhs, let rhs else { return lhs ?? rhs }
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }
}

public struct SessionUsageStatistics: Sendable, Equatable, Codable {
    public internal(set) var totals = ReportedTokenTotals()
    public internal(set) var contextTokens = 0
    public init() {}
}
