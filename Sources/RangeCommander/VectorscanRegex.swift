import Foundation
import VectorscanBridge

struct VectorscanMatchRange: Equatable, Sendable {
    let start: Int64
    let end: Int64
}

final class VectorscanRegexDatabase: @unchecked Sendable {
    private let handle: OpaquePointer

    init(pattern: String, caseSensitive: Bool) throws {
        guard !pattern.isEmpty else { throw VectorscanRegexError.emptyPattern }
        guard !pattern.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw VectorscanRegexError.invalidPattern("NUL bytes are not supported in expressions.")
        }
        var result: OpaquePointer?
        var diagnostic = [CChar](repeating: 0, count: 512)
        let status = pattern.withCString { expression in
            diagnostic.withUnsafeMutableBufferPointer { buffer in
                rc_vs_database_create(expression, caseSensitive ? 1 : 0, &result,
                                      buffer.baseAddress, buffer.count)
            }
        }
        guard status == 0, let result else {
            let message = diagnostic.withUnsafeBufferPointer { pointer in
                pointer.baseAddress.map(String.init(cString:)) ?? "Expression is unsupported."
            }
            throw VectorscanRegexError.invalidPattern(message)
        }
        handle = result
    }

    deinit { rc_vs_database_destroy(handle) }

    func makeStream(stopOnFirstMatch: Bool = false) throws -> VectorscanRegexStream {
        var stream: OpaquePointer?
        guard rc_vs_stream_create_with_mode(handle, stopOnFirstMatch ? 1 : 0, &stream) == 0, let stream else {
            throw VectorscanRegexError.streamCreationFailed
        }
        return VectorscanRegexStream(handle: stream)
    }
}

final class VectorscanRegexStream {
    private var handle: OpaquePointer?

    fileprivate init(handle: OpaquePointer) { self.handle = handle }

    deinit {
        if let handle { rc_vs_stream_destroy(handle) }
    }

    func consume(_ data: Data) throws {
        guard let handle else { throw VectorscanRegexError.streamClosed }
        guard data.count <= Int(UInt32.max) else { throw VectorscanRegexError.chunkTooLarge }
        if rc_vs_stream_is_terminated(handle) != 0 { return }
        let status = data.withUnsafeBytes { bytes in
            rc_vs_stream_scan(handle, bytes.baseAddress, bytes.count)
        }
        guard status == 0 else { throw VectorscanRegexError.scanFailed(status) }
    }

    func finish() throws -> VectorscanMatchRange? {
        guard let handle else { return matchRange }
        let status = rc_vs_stream_finish(handle)
        guard status == 0 else { throw VectorscanRegexError.scanFailed(status) }
        return currentRange(handle)
    }

    var hasTerminated: Bool {
        guard let handle else { return false }
        return rc_vs_stream_is_terminated(handle) != 0
    }

    var matchRange: VectorscanMatchRange? {
        guard let handle else { return nil }
        return currentRange(handle)
    }

    private func currentRange(_ handle: OpaquePointer) -> VectorscanMatchRange? {
        var start: UInt64 = 0
        var end: UInt64 = 0
        guard rc_vs_stream_match(handle, &start, &end) == 1,
              start <= UInt64(Int64.max), end <= UInt64(Int64.max), end >= start else { return nil }
        return VectorscanMatchRange(start: Int64(start), end: Int64(end))
    }
}

enum VectorscanRegexError: LocalizedError {
    case emptyPattern
    case invalidPattern(String)
    case streamCreationFailed
    case streamClosed
    case chunkTooLarge
    case scanFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .emptyPattern: L10n.string("search.regex.error.empty")
        case let .invalidPattern(message): L10n.string("search.regex.error.invalid", message)
        case .streamCreationFailed: L10n.string("search.regex.error.stream")
        case .streamClosed: L10n.string("search.regex.error.closed")
        case .chunkTooLarge: L10n.string("search.regex.error.chunk")
        case let .scanFailed(status): L10n.string("search.regex.error.scan", status)
        }
    }
}
