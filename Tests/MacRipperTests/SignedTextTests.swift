import Foundation
import Testing
@testable import MacRipper

/// The check of MakeMKV's signed checksum file. The other messages are signed with a throwaway key made for these tests.
@Suite struct SignedTextTests {
    @Test func acceptsMakeMKVsChecksumFile() async throws {
        let text = try await SignedText.verify(Self.makeMKVFile, key: .makeMKV)
        #expect(ToolManager.parseHashFile(text, file: "makemkv_v2.1.0_osx.dmg")
                == "0757119283b4b3f788e0042e82c9919000cab3624fcb1e5f92db1beddd6f0cbb")
        // Line ends may change on the way.
        let windows = Self.makeMKVFile.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(try await SignedText.verify(windows, key: .makeMKV) == text)
    }

    @Test func refusesAChangedChecksum() async {
        let changed = Self.makeMKVFile.replacingOccurrences(of: "0757119283", with: "0757119284")
        await #expect(throws: SignedText.Failure.invalid) { try await SignedText.verify(changed, key: .makeMKV) }
        let added = Self.makeMKVFile.replacingOccurrences(
            of: "\n-----BEGIN PGP SIGNATURE", with: "\n\(String(repeating: "0", count: 64))  other.dmg\n-----BEGIN PGP SIGNATURE")
        await #expect(throws: SignedText.Failure.invalid) { try await SignedText.verify(added, key: .makeMKV) }
    }

    @Test func refusesOtherKeys() async {
        await #expect(throws: SignedText.Failure.otherKey(Self.testKey.fingerprint)) {
            try await SignedText.verify(Self.sha256, key: .makeMKV)
        }
        // A forged signature can name any key; the mathematics must not match.
        await #expect(throws: SignedText.Failure.invalid) { try await SignedText.verify(Self.forged, key: .makeMKV) }
    }

    @Test func readsEscapedLinesAndSHA512() async throws {
        for message in [Self.sha256, Self.sha512] {
            #expect(try await SignedText.verify(message, key: Self.testKey)
                    == "first line\n- a list item\n\n-----last line")
        }
    }

    @Test func refusesWeakHashesAndUnsignedText() {
        func fails(_ message: String) -> Bool {
            do { _ = try SignedText.parse(message, key: Self.testKey); return false } catch { return error is SignedText.Failure }
        }
        #expect(!fails(Self.sha256))
        #expect(fails(Self.sha1))
        #expect(fails(""))
        #expect(fails("0757119283b4b3f788e0042e82c9919000cab3624fcb1e5f92db1beddd6f0cbb  makemkv_v2.1.0_osx.dmg"))
        // Text outside the signed part could be taken for signed text.
        #expect(fails("unsigned\n" + Self.sha256))
        #expect(fails(Self.sha256.replacingOccurrences(of: "Hash: SHA256", with: "Hash: SHA256\nunsigned")))
        #expect(fails(Self.sha256.replacingOccurrences(of: "- -----last line", with: "-----last line")))
        // Whatever follows the signature is ignored, not returned.
        #expect(try! SignedText.parse(Self.sha256 + "unsigned\n", key: Self.testKey).text.contains("unsigned") == false)
    }

    /// A damaged file must lead to an error, never to a crash or to accepted text.
    @Test func survivesDamagedSignatures() throws {
        let parts = Self.sha256.components(separatedBy: "-----BEGIN PGP SIGNATURE-----\n\n")
        let armor = parts[1].components(separatedBy: "\n-----END")[0].replacingOccurrences(of: "\n", with: "")
        let packet = try #require(Data(base64Encoded: armor))
        let good = try SignedText.parse(Self.sha256, key: Self.testKey)
        func parse(_ data: Data) -> SignedText.Parsed? {
            let message = parts[0] + "-----BEGIN PGP SIGNATURE-----\n\n\(data.base64EncodedString())\n-----END PGP SIGNATURE-----\n"
            return try? SignedText.parse(message, key: Self.testKey)
        }
        #expect(parse(packet) == good)
        #expect(parse(packet + packet) == nil)
        for length in 0..<packet.count { #expect(parse(packet.prefix(length)) == nil) }
        for index in packet.indices {
            for value in [0, 1, 0x7F, 0x80, 0xBF, 0xC0, 0xE0, 0xFF] as [UInt8] {
                var damaged = packet
                damaged[index] = value
                _ = parse(damaged)
            }
        }
    }

    private static let testKey = SignedText.Key(owner: "Tests", fingerprint: "00112233445566778899AABBCCDDEEFF00112233", publicKey: """
        MIIBtjCCASsGByqGSM44BAEwggEeAoGBAI46BPTxaH+hIYf3I4stEvRmo7JT9/D/GXRyY2PgbkXnC7N0ZlogY6KgivkXa/W+l1TZ6v4LGmHC
        kWZnYDuNcx9ULAExPV0cKYhat9iFLVFfWOyzMzlRRqMsTRPCDE4x/hk12lZYRPaiXrEmMK/ixU4eivXlMdgQby5XoEq9S0FlAhUAtJR1NM0i
        TowLZ4iXnxwesBvouZMCgYAgO/n5KLUdCjSYYs2w+DvtsLkjaGmQWx3470fQVpAr/uo9P7YVw6QhXWSKVSIanPDcGoCQt+6alP8LrqusQrWj
        jPiwAeypa5IpEnuo/a3VseMpzJ6EA+g/luV01sC9Vof/bsygxh0hOT8Dwz/OTTIwHC0GzVMeBaRkvKN3VqSFdQOBhAACgYBsU18iFegROL3A
        2fWFq/Arf2ySx2xaK86mY2W/wDPxJU/EIWjZqFREiGijXzzVgTL0M/e5fY6GXvAG8yNYqxWkdax+xzwoOBtkOTm09gjpjUnoOyO8IxumjW94
        rkTs3460nuA/Ke20992H4bbq/rdSJuJQP9OlN2vztz6yl7G6bA==
        """)

    /// https://www.makemkv.com/download/makemkv-sha-2.1.0.txt
    private static let makeMKVFile = """
        -----BEGIN PGP SIGNED MESSAGE-----
        Hash: SHA256

        c7541876c12fab3f408b2f32418bed5cc3b87abbbf9704201f35dc763b683aa8  MakeMKV_v2.1.0_win_x86.zip
        909a02f46f5189d548573b13b12131e2343d02ceeba06f456b2dbf09abafe3dc  Setup_MakeMKV_v2.1.0.exe
        4f8b9d23bca6721193faf65be88acfa02513a7a683cb4deaf87cf17170c51b79  makemkv-bin-2.1.0.tar.gz
        352123e47030b2445817900f4553940935e973490831e5bae10dc724903f3161  makemkv-oss-2.1.0.tar.gz
        0757119283b4b3f788e0042e82c9919000cab3624fcb1e5f92db1beddd6f0cbb  makemkv_v2.1.0_osx.dmg
        -----BEGIN PGP SIGNATURE-----
        Version: GnuPG v2

        iHUEAREIAB0WIQQuzyMwXx/AsyABZzOU4wg6GAQmlwUCaxhkkAAKCRCU4wg6GAQm
        lxmyAP46MBIvBd4uqQQRfi7h+A/0QK9VYya7eTje/NR2lh8qyAD/YTVQzim7hchl
        pSYH6jaOuLtD0V3tZ8CvUL+FnvWtvUM=
        =qAvR
        -----END PGP SIGNATURE-----

        """

    private static let sha256 = """
        -----BEGIN PGP SIGNED MESSAGE-----
        Hash: SHA256

        first line
        - - a list item\u{20}\u{20}

        - -----last line
        -----BEGIN PGP SIGNATURE-----

        iFMEAREIAB0WIQQAESIzRFVmd4iZqrvM3e7/ABEiMwUCZVPxAAAASuEAoIQTwMRP
        jrPuyAcNKEtYCXkX77i4AKCUb8IKoF/p8RwoPrJcGuYJIYZphA==
        -----END PGP SIGNATURE-----

        """

    private static let sha512 = """
        -----BEGIN PGP SIGNED MESSAGE-----
        Hash: SHA512

        first line
        - - a list item\u{20}\u{20}

        - -----last line
        -----BEGIN PGP SIGNATURE-----

        iFMEAREKAB0WIQQAESIzRFVmd4iZqrvM3e7/ABEiMwUCZVPxAAAAdCcAnRbv2QUd
        WpgLXWhnVDHb1+GBm8LrAJ92GE3a2HirlCdQsmpiDWZ5lPOg1g==
        -----END PGP SIGNATURE-----

        """

    private static let sha1 = """
        -----BEGIN PGP SIGNED MESSAGE-----
        Hash: SHA1

        first line
        - - a list item\u{20}\u{20}

        - -----last line
        -----BEGIN PGP SIGNATURE-----

        iFMEARECAB0WIQQAESIzRFVmd4iZqrvM3e7/ABEiMwUCZVPxAAAAqiEAnjTpDBxf
        Hgm1tiAtzAbHiycGxc7+AJ9gLjm0qUgKXdeS29PaSvA9ctF/UA==
        -----END PGP SIGNATURE-----

        """

    private static let forged = """
        -----BEGIN PGP SIGNED MESSAGE-----
        Hash: SHA256

        0000000000000000000000000000000000000000000000000000000000000000  makemkv_v9.9.9_osx.dmg
        -----BEGIN PGP SIGNATURE-----

        iFMEAREIAB0WIQQuzyMwXx/AsyABZzOU4wg6GAQmlwUCZVPxAAAAC9EAn1mRzR2J
        e5J4+uwJ1eGBGmUjbUFcAKClC22nwYthwr6yZtfw9PuujzFHcA==
        -----END PGP SIGNATURE-----

        """
}
