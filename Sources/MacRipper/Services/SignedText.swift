import Foundation

/// Checks text signed with OpenPGP ("-----BEGIN PGP SIGNED MESSAGE-----", RFC 9580) against one known key.
///
/// Only what the check needs is supported: one version 4 text signature made with a DSA key. Everything else is refused.
/// The signature itself is verified by the OpenSSL that is part of macOS, so GnuPG does not have to be installed.
enum SignedText {
    struct Key {
        let owner: String
        /// SHA-1 fingerprint of the OpenPGP key, upper case.
        let fingerprint: String
        /// The same key as DER SubjectPublicKeyInfo in Base64, the form OpenSSL reads.
        let publicKey: String
    }

    enum Failure: LocalizedError, Equatable {
        case malformed(String)
        case otherKey(String)
        case invalid

        var errorDescription: String? {
            switch self {
            case .malformed(let what): "The signature cannot be read (\(what))"
            case .otherKey(let fingerprint): "Signed with an unknown key (\(fingerprint))"
            case .invalid: "The signature is not valid"
            }
        }
    }

    /// What OpenSSL needs to check a signature.
    struct Parsed: Equatable {
        /// The signed text. Anything around it in the file is not covered by the signature.
        var text: String
        /// The bytes that were hashed: the text with CRLF line ends, followed by the signature's own data.
        var signedData: Data
        var digest: String
        /// The signature as DER, SEQUENCE { r, s }.
        var signature: Data
    }

    /// Returns the signed part of `message`. Throws unless `key` signed exactly this text.
    static func verify(_ message: String, key: Key) async throws -> String {
        let parsed = try parse(message, key: key)
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("macRipper-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let pem = "-----BEGIN PUBLIC KEY-----\n\(key.publicKey)\n-----END PUBLIC KEY-----\n"
        let keyFile = folder.appendingPathComponent("key.pem")
        let signatureFile = folder.appendingPathComponent("signature.der")
        let dataFile = folder.appendingPathComponent("data")
        try Data(pem.utf8).write(to: keyFile)
        try parsed.signature.write(to: signatureFile)
        try parsed.signedData.write(to: dataFile)
        let output: String
        do {
            output = try await ProcessRunner().run(
                "/usr/bin/openssl",
                ["dgst", "-\(parsed.digest)", "-verify", keyFile.path, "-signature", signatureFile.path, dataFile.path],
                timeout: 30)
        } catch let error as ProcessError where error.status == 1 && error.tail.contains("Verification Failure") {
            throw Failure.invalid
        }
        guard output.trimmingCharacters(in: .whitespacesAndNewlines) == "Verified OK" else { throw Failure.invalid }
        return parsed.text
    }

    // MARK: - Parsing

    static func parse(_ message: String, key: Key) throws -> Parsed {
        // "\r\n" is a single Character in Swift, so this splits at both kinds of line ends.
        var lines = message.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
            .map(String.init)[...]
        guard lines.popFirst() == "-----BEGIN PGP SIGNED MESSAGE-----" else { throw Failure.malformed("no signed text") }
        while let header = lines.popFirst(), !header.isEmpty {
            // Other headers are not part of the signature and could pass for signed text.
            guard header.hasPrefix("Hash: ") else { throw Failure.malformed("unexpected header") }
        }
        guard let end = lines.firstIndex(of: "-----BEGIN PGP SIGNATURE-----") else {
            throw Failure.malformed("no signature")
        }
        // Trailing blanks are not signed; lines that begin with a dash are escaped with "- ".
        let text = try lines[..<end].map { line -> String in
            var line = line[...]
            if line.hasPrefix("- ") {
                line = line.dropFirst(2)
            } else if line.hasPrefix("-") {
                throw Failure.malformed("unescaped line")
            }
            while let last = line.last, last == " " || last == "\t" { line.removeLast() }
            return String(line)
        }

        let body = try signatureBody(in: lines[(end + 1)...])
        var reader = Reader(bytes: body[...])
        let head = try reader.take(4)
        guard head[0] == 4, head[1] == 1 else { throw Failure.malformed("kind of signature") }
        guard head[2] == 17 else { throw Failure.malformed("not a DSA signature") }
        let digest: String
        switch head[3] {
        case 8: digest = "sha256"
        case 10: digest = "sha512"
        default: throw Failure.malformed("hash algorithm") // SHA-1 and MD5 are not safe any more.
        }
        let hashedLength = try reader.number(2)
        let hashed = try reader.take(hashedLength)
        if let signer = try issuer(in: hashed), signer != key.fingerprint { throw Failure.otherKey(signer) }
        let signedPart = Data(body[..<reader.position])
        let unhashedLength = try reader.number(2)
        _ = try reader.take(unhashedLength)
        _ = try reader.take(2) // the first bytes of the hash, a hint for finding the right key
        let r = try reader.integer(), s = try reader.integer()
        guard reader.isAtEnd else { throw Failure.malformed("extra data") }

        var signedData = Data(text.joined(separator: "\r\n").utf8)
        signedData += signedPart
        signedData += [4, 0xFF] + withUnsafeBytes(of: UInt32(signedPart.count).bigEndian, Array.init)
        return Parsed(text: text.joined(separator: "\n"), signedData: signedData, digest: digest,
                      signature: Data(der(0x30, der(2, r) + der(2, s))))
    }

    /// Decodes the armor and returns the body of the one signature packet in it.
    private static func signatureBody(in armor: ArraySlice<String>) throws -> [UInt8] {
        guard let end = armor.firstIndex(of: "-----END PGP SIGNATURE-----"),
              let blank = armor[..<end].firstIndex(of: "") else { throw Failure.malformed("armor") }
        var base64 = armor[(blank + 1)..<end]
        if base64.last?.hasPrefix("=") == true { base64.removeLast() } // checksum against transmission errors
        guard let data = Data(base64Encoded: base64.joined()) else { throw Failure.malformed("armor") }

        var reader = Reader(bytes: [UInt8](data)[...])
        let tag = try reader.number(1)
        let length: Int
        if tag == 0xC2 {
            let first = try reader.number(1)
            switch first {
            case ..<192: length = first
            case ..<224: length = (first - 192) << 8 + (try reader.number(1)) + 192
            case 255: length = try reader.number(4)
            default: throw Failure.malformed("packet")
            }
        } else if tag & 0xFC == 0x88, tag != 0x8B {
            length = try reader.number(1 << (tag & 3))
        } else {
            throw Failure.malformed("packet")
        }
        let body = try reader.take(length)
        guard reader.isAtEnd else { throw Failure.malformed("extra data") }
        return Array(body)
    }

    /// The fingerprint of the signing key, which newer versions of GnuPG store in the signature.
    private static func issuer(in subpackets: ArraySlice<UInt8>) throws -> String? {
        var reader = Reader(bytes: subpackets)
        while !reader.isAtEnd {
            var length = try reader.number(1)
            if length == 255 {
                length = try reader.number(4)
            } else if length >= 192 {
                length = (length - 192) << 8 + (try reader.number(1)) + 192
            }
            let packet = Array(try reader.take(length))
            // Type 33, followed by the key's version and its fingerprint.
            if let type = packet.first, type & 0x7F == 33 {
                return packet.dropFirst(2).map { String(format: "%02X", $0) }.joined()
            }
        }
        return nil
    }

    private static func der(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        // r and s of a DSA key have at most 32 bytes, so the short form of the length is enough.
        [tag, UInt8(content.count)] + content
    }

    private struct Reader {
        let bytes: ArraySlice<UInt8>
        private(set) var position: Int

        init(bytes: ArraySlice<UInt8>) {
            self.bytes = bytes
            position = bytes.startIndex
        }

        var isAtEnd: Bool { position == bytes.endIndex }

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, count <= bytes.endIndex - position else { throw Failure.malformed("too short") }
            defer { position += count }
            return bytes[position..<(position + count)]
        }

        mutating func number(_ count: Int) throws -> Int { try take(count).reduce(0) { $0 << 8 | Int($1) } }

        /// A multiprecision integer as the content of a DER INTEGER.
        mutating func integer() throws -> [UInt8] {
            let bits = try number(2)
            guard (1...256).contains(bits) else { throw Failure.malformed("number") }
            let value = Array(try take((bits + 7) / 8).drop { $0 == 0 })
            guard let first = value.first else { throw Failure.malformed("number") }
            return first >= 0x80 ? [0] + value : value
        }
    }
}

extension SignedText.Key {
    /// "MakeMKV (signature) <support@makemkv.com>", DSA 2048, made in May 2017. It signs the checksum files of all versions
    /// since then. It is part of the app on purpose: a key loaded from the web could be replaced along with the download.
    static let makeMKV = SignedText.Key(
        owner: "MakeMKV",
        fingerprint: "2ECF23305F1FC0B32001673394E3083A18042697",
        publicKey: """
        MIIDRjCCAjkGByqGSM44BAEwggIsAoIBAQC1hyffUwq8phbU6oeYntxU3hdwpeAH4OjACQsKuVvRGJTB97FOafSDTcjNQarZZ1gb2wnTg7F/
        v57DYa4YIIJ7gxRiNtZGcGFoNFWyJpefCGQZgXRRsSZ4ohQC+SKNW2Opnoqz8o/g/4wxF20v65iO8yl8srEzqyqIzoYrOtyHPr4PBOGtijyy
        x90UOlQjQPUZxB1BgunepdW0W/7gIJJ3as1q9A0ixrNXqtvOlwZSrpsxLgJoUt+6zol+hi/RghYU/cX7g49z1yF4oWFFjdfIuCPAmawzKK3t
        YnO9ET9jQ3WvHd34KXE9oRBlOmxheFmTa2KPEpzkQpM4H8g8pFfnAiEAthhHj8WOwQO9IKKwXEcvmizMoC1xQQTwOqtQeURSk0cCggEASxs+
        d5Sf/8z033e6MqShOQ96SbBNXi8AyV32vqNWWW3dRrrUglUoSJuWZdScFrFSEdNBSsViRIXhyY9quUszou4FN5ASdPE+wV1Iy9uneKdb0FAL
        YV5A1YHJphlGzme1sxoCC7SULf16tZ4pw+JVq3Yb3zUyUmqw6j0bMlZlfqFgxR+hIvV3SYKSb5ckROJZi3XtCMi5VvzU/jhbcAjt3ID8Miax
        MEAVf74JtStYuiCjupQKbDO1ESkY7LisM9fhTMIQxK1RJB81WQPMaG4wIiGubPFC+brp64H74XVcoVMczkWh2aGod+FmiVhKjFmjFlURoe0Q
        Fllfb5zsJRypWQOCAQUAAoIBAGq6dfOMzDNZF/3Dl5OkZE97v2bUXZAh1Ft39ZoYsDflVKz9hh4BrdP8rOL2FN+XuTjM9ZzgphFpGyJ4mxQ4
        RzqckMWVQuBuxwBDV2HjRFTA/R7lA2Q7Bd3ahQ3jYA1q9uBDCJJmHeb0A0pW089iJz2RRuaAksHmPfIRpLPY2Ojg2uBlijUjq4fjgYSo5IvA
        DNWRi7qEzP3TAh34Eklt0HJwVXY5iCqUaCGUF/pnxzjYKk7nYklG8HhegQ9DE85cC7jJvrorX/I8q2wOTtlJ7V5GDw+0ahhCHQFsEGGAxVo5
        qg3de130e48bICjOm1te/RnADw+3N1pIbcf5D6hFkVE=
        """)
}
