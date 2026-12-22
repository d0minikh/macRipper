import Foundation

/// Reading and writing with one reused buffer. `FileHandle.read(upToCount:)` is unsuitable for long loops: it hands
/// out autoreleased data that is only freed when the surrounding task or queue block ends (copying a 25 GB disc would
/// pile up 25 GB), and on a pipe it waits until all requested bytes have arrived instead of returning what is there.
enum RawIO {
    /// Reads whatever is available, at most the buffer's size. Returns 0 at the end of the file.
    static func read(_ descriptor: Int32, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while true {
            let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
            if count >= 0 { return count }
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    static func write(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) throws {
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
            if count >= 0 {
                offset += count
            } else if errno != EINTR {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// Calls `body` with each chunk until the end of the file, `limit` bytes, or until `body` returns false.
    /// Returns the number of bytes read. Raw devices need a chunk size that is a multiple of their sector size.
    @discardableResult
    static func forEachChunk(_ descriptor: Int32, size: Int, limit: UInt64 = .max,
                             _ body: (UnsafeRawBufferPointer) throws -> Bool) throws -> UInt64 {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16384)
        defer { buffer.deallocate() }
        var total: UInt64 = 0
        while total < limit {
            let wanted = Int(min(UInt64(size), limit - total))
            let count = try read(descriptor, into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<wanted]))
            if count == 0 { break }
            total += UInt64(count)
            // Whatever `body` creates is released per chunk, not at the end of the loop.
            let proceed = try autoreleasepool { try body(UnsafeRawBufferPointer(rebasing: buffer[..<count])) }
            if !proceed { break }
        }
        return total
    }
}
