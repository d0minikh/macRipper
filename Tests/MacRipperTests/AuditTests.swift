import Foundation
import Testing
@testable import MacRipper

@Suite struct AuditTests {
    @Test func coverAddressesMustBeHTTPS() {
        #expect(CoverArt.httpsURL("http://coverartarchive.org/a.jpg")?.absoluteString == "https://coverartarchive.org/a.jpg")
        #expect(CoverArt.httpsURL("https://is1-ssl.mzstatic.com/a.jpg") != nil)
        #expect(CoverArt.httpsURL("file:///etc/passwd") == nil)
        #expect(CoverArt.httpsURL("ftp://example.com/a.jpg") == nil)
        #expect(CoverArt.httpsURL("https:///a.jpg") == nil)
    }

    @Test func fetchRefusesOtherSchemes() async {
        await #expect(throws: MetadataError.self) { try await CoverArt.fetch(URL(fileURLWithPath: "/etc/hosts")) }
    }

    @Test func chunkOffsetNearTheIntegerLimitDoesNotTrap() {
        // moov › co64 with one entry holding Int.max.
        var co64: [UInt8] = [0, 0, 0, 24] + Array("co64".utf8) + [0, 0, 0, 0, 0, 0, 0, 1]
        co64 += [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        var moov: [UInt8] = [0, 0, 0, 32] + Array("moov".utf8) + co64
        MP4Tag.shiftChunkOffsets(&moov, by: 4096, after: 0)
        #expect(moov.count == 32)
    }

    @Test func runnerStopsAToolAfterItsTimeout() async {
        let start = Date()
        await #expect(throws: ProcessError.self) {
            try await ProcessRunner().run("/bin/sleep", ["30"], timeout: 1)
        }
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test func runnerWithoutTimeoutStillReturnsOutput() async throws {
        #expect(try await ProcessRunner().run("/bin/echo", ["hello"], timeout: 30) == "hello\n")
    }
}
