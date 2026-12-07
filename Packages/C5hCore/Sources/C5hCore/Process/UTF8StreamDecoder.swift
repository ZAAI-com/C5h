import Foundation

/// Decodes a UTF-8 byte stream that arrives in arbitrary chunks (PTY reads)
/// without splitting multi-byte characters: an incomplete trailing sequence
/// is held back until the next chunk completes it. Decoding each chunk on its
/// own turns a split `█` into U+FFFD replacement characters, which garbles the
/// transcript and shifts every later column on that line of a replayed screen.
struct UTF8StreamDecoder: Sendable {
    private var pending: [UInt8] = []

    mutating func decode(_ bytes: [UInt8]) -> String {
        let buffer = pending + bytes
        let complete = Self.completePrefixLength(of: buffer)
        pending = Array(buffer[complete...])
        return String(decoding: buffer[..<complete], as: UTF8.self)
    }

    /// Length of the longest prefix that does not end inside a multi-byte
    /// sequence. Invalid bytes are left in the prefix so decoding substitutes
    /// them instead of holding them back forever.
    static func completePrefixLength(of bytes: [UInt8]) -> Int {
        var index = bytes.count - 1
        var continuationBytes = 0
        while index >= 0, continuationBytes < 3, bytes[index] & 0xC0 == 0x80 {
            continuationBytes += 1
            index -= 1
        }
        guard index >= 0 else { return bytes.count }
        let expectedLength: Int
        switch bytes[index] {
        case 0x00...0x7F: expectedLength = 1
        case 0xC2...0xDF: expectedLength = 2
        case 0xE0...0xEF: expectedLength = 3
        case 0xF0...0xF4: expectedLength = 4
        default: return bytes.count
        }
        return bytes.count - index < expectedLength ? index : bytes.count
    }
}
