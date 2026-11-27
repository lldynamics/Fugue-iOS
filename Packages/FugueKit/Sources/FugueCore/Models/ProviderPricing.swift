import CoreFoundation
import Foundation

/// USD per million text tokens, in the same units used by the request ledger.
public struct ProviderPricing: Equatable, Sendable {
    public let input: Double
    public let output: Double
    public var cachedInput: Double?
    public var cacheWrite: Double?
    public var longContextInput: Double? = nil
    public var longContextOutput: Double? = nil
    public var longContextCachedInput: Double? = nil
    public let source: ModelPriceSource

    public init(
        input: Double,
        output: Double,
        cachedInput: Double? = nil,
        cacheWrite: Double? = nil,
        longContextInput: Double? = nil,
        longContextOutput: Double? = nil,
        longContextCachedInput: Double? = nil,
        source: ModelPriceSource
    ) {
        self.input = input
        self.output = output
        self.cachedInput = cachedInput
        self.cacheWrite = cacheWrite
        self.longContextInput = longContextInput
        self.longContextOutput = longContextOutput
        self.longContextCachedInput = longContextCachedInput
        self.source = source
    }

    public func apply(to model: inout ModelSpec) {
        model.inputPricePerMillion = input
        model.outputPricePerMillion = output
        model.cacheReadPricePerMillion = cachedInput
        model.cacheWritePricePerMillion = cacheWrite
        model.longContextInputPricePerMillion = longContextInput
        model.longContextOutputPricePerMillion = longContextOutput
        model.longContextCachedInputPricePerMillion = longContextCachedInput
        model.priceCurrency = "USD"
        model.priceSource = source
    }

    public static func applyRouter(_ pricing: [String: Any], to model: inout ModelSpec) {
        func number(_ key: String) -> Double? {
            if let text = pricing[key] as? String { return Double(text) }
            guard let value = pricing[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return value.doubleValue
        }
        func perMillion(_ key: String) -> Double? {
            number(key).flatMap { PricingValidation.validPrice($0 * 1_000_000) }
        }
        if number("prompt") == -1 || number("completion") == -1 {
            model.priceSource = .variableRoute
            return
        }
        guard let input = perMillion("prompt"), let output = perMillion("completion") else { return }
        ProviderPricing(
            input: input,
            output: output,
            cachedInput: perMillion("input_cache_read"),
            cacheWrite: perMillion("input_cache_write"),
            source: .openRouter
        ).apply(to: &model)
    }

    public static func openAIStandardTable(_ markdown: String) -> [String: ProviderPricing] {
        var result: [String: ProviderPricing] = [:]
        var inStandard = false
        var columns: [String] = []
        for raw in markdown.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                if inStandard { break }
                inStandard = line.lowercased() == "### standard pricing data"
                continue
            }
            guard inStandard, line.hasPrefix("|") else {
                columns = []
                continue
            }
            let cells = line.dropFirst().split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = cells.first else { continue }
            if first == "Model" {
                columns = cells.map { $0.lowercased() }
                continue
            }
            let tiered = columns.contains("short context input")
            func cellPrice(_ heading: String) -> Double? {
                guard let index = columns.firstIndex(of: heading), index < cells.count,
                      cells[index].hasPrefix("$") else { return nil }
                return PricingValidation.validPrice(Double(cells[index].dropFirst()))
            }
            func price(_ name: String) -> Double? {
                cellPrice(tiered ? "short context " + name : name)
            }
            guard let input = price("input"), let output = price("output"),
                  let id = first.split(separator: " ").first,
                  id.wholeMatch(of: #/[a-z0-9][a-z0-9._-]*/#) != nil else { continue }
            result[String(id)] = ProviderPricing(
                input: input,
                output: output,
                cachedInput: price("cached input"),
                longContextInput: tiered ? cellPrice("long context input") : nil,
                longContextOutput: tiered ? cellPrice("long context output") : nil,
                longContextCachedInput: tiered ? cellPrice("long context cached input") : nil,
                source: tiered ? .openAIShortContext : .openAIStandard
            )
        }
        return result
    }
}
