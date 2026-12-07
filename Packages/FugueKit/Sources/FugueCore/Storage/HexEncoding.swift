private let lowercaseHexDigits = Array("0123456789abcdef".utf8)

public extension Sequence where Element == UInt8 {
    /// Lowercase, two-digit-per-byte encoding used in persistent identifiers and signatures.
    func lowercaseHexString() -> String {
        var result = [UInt8]()
        result.reserveCapacity(underestimatedCount * 2)
        for byte in self {
            result.append(lowercaseHexDigits[Int(byte >> 4)])
            result.append(lowercaseHexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}
