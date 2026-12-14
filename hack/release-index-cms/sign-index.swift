/*
Copyright The k3sm Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// sign-index.swift -- the CMS steps of hack/release/sign-index.sh. A hack
// tool, not part of the package: the script compiles it into its private work
// directory and runs it from there.
//
//   sign <common-name> <in> <out>  sign <in> with the one keychain identity
//                                  whose certificate common name is exactly
//                                  <common-name>: CMS SignedData, one signer,
//                                  the content attached, SHA-256, the chain
//                                  with its root; written definite-length
//   normalize <in> <out>           rewrite BER (indefinite lengths,
//                                  constructed OCTET STRINGs) as
//                                  definite-length encoding
//   inspect <p7m>                  print the SignedData facts the script checks
//   reply-status <tsr>             print an RFC 3161 reply's PKIStatus
//   imprint <token>                print a timestamp token's message imprint:
//                                  <hash algorithm OID> <hex>
//
// `sign` finds the identity in the default keychain search list and hands it
// to CMSEncoder. It never exports, prints or copies key material and never
// reads a password; the system may ask the person at the Mac to allow the
// key's use. No other command touches a keychain.

import Foundation
import Security

indirect enum Node {
    case primitive(UInt8, [UInt8])
    case constructed(UInt8, [Node])

    var tag: UInt8 {
        switch self {
        case .primitive(let t, _), .constructed(let t, _): t
        }
    }

    var children: [Node] {
        if case .constructed(_, let c) = self { return c }
        fail("element 0x\(String(tag, radix: 16)) is not constructed")
    }

    var value: [UInt8] {
        if case .primitive(_, let v) = self { return v }
        fail("element 0x\(String(tag, radix: 16)) is not primitive")
    }

    func encoded() -> [UInt8] {
        let body: [UInt8]
        switch self {
        case .primitive(_, let v): body = v
        case .constructed(_, let c): body = c.flatMap { $0.encoded() }
        }
        return [tag] + Self.length(body.count) + body
    }

    static func length(_ n: Int) -> [UInt8] {
        if n < 0x80 { return [UInt8(n)] }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    /// Definite lengths throughout, and a constructed OCTET STRING (0x24)
    /// folded into one primitive OCTET STRING. Nothing else changes, so a
    /// signature over DER-encoded signed attributes and a digest over the
    /// content octets both still hold.
    func normalized() -> Node {
        switch self {
        case .primitive: return self
        case .constructed(0x24, let c):
            return .primitive(0x04, c.flatMap { $0.normalized().value })
        case .constructed(let t, let c):
            return .constructed(t, c.map { $0.normalized() })
        }
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("sign-index.swift: \(message)\n".utf8))
    exit(1)
}

/// Parses BER: definite lengths, and indefinite lengths on constructed
/// elements (ended by 00 00). Single-byte tags only, nesting at most 64 deep.
func parse(_ b: [UInt8], _ i: inout Int, depth: Int = 0) -> Node {
    guard depth < 64 else { fail("nested too deep at \(i)") }
    guard i + 2 <= b.count else { fail("truncated element at \(i)") }
    let tag = b[i]
    guard tag & 0x1F != 0x1F else { fail("multi-byte tag at \(i)") }
    var n = Int(b[i + 1])
    i += 2
    if n == 0x80 {
        guard tag & 0x20 != 0 else { fail("indefinite length on a primitive at \(i)") }
        var children: [Node] = []
        while true {
            guard i + 2 <= b.count else { fail("unterminated indefinite length at \(i)") }
            if b[i] == 0, b[i + 1] == 0 {
                i += 2
                return .constructed(tag, children)
            }
            children.append(parse(b, &i, depth: depth + 1))
        }
    }
    if n & 0x80 != 0 {
        let k = n & 0x7F
        guard k >= 1, k <= 4, i + k <= b.count else { fail("bad length at \(i)") }
        n = 0
        for _ in 0..<k {
            n = n << 8 | Int(b[i])
            i += 1
        }
    }
    guard i + n <= b.count else { fail("length past the end at \(i)") }
    let end = i + n
    if tag & 0x20 == 0 {
        defer { i = end }
        return .primitive(tag, Array(b[i..<end]))
    }
    var children: [Node] = []
    while i < end {
        children.append(parse(b, &i, depth: depth + 1))
    }
    guard i == end else { fail("child overran its parent") }
    return .constructed(tag, children)
}

func read(_ path: String) -> [UInt8] {
    guard let d = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return Array(d)
}

/// Writes a new file; refuses one that exists.
func write(_ bytes: [UInt8], _ path: String) {
    do {
        try Data(bytes).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    } catch {
        fail("cannot write \(path)")
    }
}

func load(_ path: String) -> Node {
    let b = read(path)
    var i = 0
    let root = parse(b, &i)
    guard i == b.count else { fail("trailing bytes in \(path)") }
    return root
}

func oid(_ node: Node) -> String {
    guard node.tag == 0x06 else { fail("not an OID") }
    let v = node.value
    guard let first = v.first else { fail("empty OID") }
    var parts = [String(min(Int(first) / 40, 2)), String(Int(first) - min(Int(first) / 40, 2) * 40)]
    var acc = 0
    for byte in v.dropFirst() {
        acc = acc << 7 | Int(byte & 0x7F)
        if byte & 0x80 == 0 {
            parts.append(String(acc))
            acc = 0
        }
    }
    return parts.joined(separator: ".")
}

let idSignedData = "1.2.840.113549.1.7.2"
let idTimeStampToken = "1.2.840.113549.1.9.16.2.14"

/// ContentInfo { contentType, [0] SignedData }: the SignedData's fields.
func signedData(_ root: Node) -> [Node] {
    let info = root.children
    guard info.count == 2, oid(info[0]) == idSignedData, info[1].tag == 0xA0 else { fail("not CMS SignedData") }
    let sd = info[1].children
    guard sd.count == 1, sd[0].tag == 0x30 else { fail("no SignedData") }
    return sd[0].children
}

/// AlgorithmIdentifier -> its OID.
func algorithm(_ node: Node) -> String {
    guard node.tag == 0x30, let first = node.children.first else { fail("not an AlgorithmIdentifier") }
    return oid(first)
}

func inspect(_ path: String) {
    let sd = signedData(load(path))
    guard sd.count >= 4, sd[1].tag == 0x31, sd[2].tag == 0x30, let signerSet = sd.last, signerSet.tag == 0x31 else {
        fail("SignedData has the wrong shape")
    }
    print("digest-algorithms=" + sd[1].children.map(algorithm).joined(separator: ","))
    let encap = sd[2].children
    guard let encapType = encap.first else { fail("no encapsulated content type") }
    print("econtent-type=" + oid(encapType))
    print("econtent=" + (encap.count == 2 && encap[1].tag == 0xA0 ? "attached" : "detached"))
    let certificates = sd.first { $0.tag == 0xA0 }?.children.count ?? 0
    print("certificates=\(certificates)")
    let signers = signerSet.children
    print("signers=\(signers.count)")
    for (n, signer) in signers.enumerated() {
        let fields = signer.children
        guard fields.count >= 5 else { fail("signer \(n) has the wrong shape") }
        print("signer.\(n).digest=" + algorithm(fields[2]))
        var tokens = 0
        if let unsigned = fields.last, unsigned.tag == 0xA1 {
            for attribute in unsigned.children {
                let parts = attribute.children
                guard parts.count == 2 else { fail("signer \(n) has a malformed attribute") }
                if oid(parts[0]) == idTimeStampToken { tokens += parts[1].children.count }
            }
        }
        print("signer.\(n).timestamp-tokens=\(tokens)")
    }
}

/// TimeStampResp { PKIStatusInfo { status, ... }, token OPTIONAL }.
func replyStatus(_ path: String) {
    let resp = load(path).children
    guard let info = resp.first, info.tag == 0x30, let status = info.children.first, status.tag == 0x02,
          status.value.count == 1
    else { fail("not a timestamp reply") }
    print(status.value[0])
}

/// The token's TSTInfo { version, policy, messageImprint { hashAlgorithm, hashedMessage }, ... }.
func imprint(_ path: String) {
    let sd = signedData(load(path))
    guard sd.count >= 3, sd[2].tag == 0x30 else { fail("token has the wrong shape") }
    let encap = sd[2].children
    guard encap.count == 2, oid(encap[0]) == "1.2.840.113549.1.9.16.1.4", encap[1].tag == 0xA0,
          let octets = encap[1].children.first
    else { fail("token holds no TSTInfo") }
    let tst = octets.normalized().value
    var i = 0
    let info = parse(tst, &i).children
    guard i == tst.count, info.count >= 3, info[2].tag == 0x30, info[2].children.count == 2 else {
        fail("TSTInfo has the wrong shape")
    }
    let hashed = info[2].children[1]
    guard hashed.tag == 0x04 else { fail("no hashed message") }
    print(algorithm(info[2].children[0]) + " " + hashed.value.map { String(format: "%02x", $0) }.joined())
}

func commonName(_ identity: SecIdentity) -> String? {
    var certificate: SecCertificate?
    guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { return nil }
    var name: CFString?
    guard SecCertificateCopyCommonName(certificate, &name) == errSecSuccess, let name else { return nil }
    return name as String
}

func sign(commonName wanted: String, _ input: String, _ output: String) {
    let content = read(input)
    guard !content.isEmpty else { fail("empty content: \(input)") }
    let query: [String: Any] = [
        kSecClass as String: kSecClassIdentity,
        kSecMatchLimit as String: kSecMatchLimitAll,
        kSecReturnRef as String: true,
    ]
    var found: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &found)
    guard status == errSecSuccess || status == errSecItemNotFound else {
        fail("the keychain search failed (OSStatus \(status))")
    }
    let identities = (found as? [Any] ?? []).map { $0 as! SecIdentity }
    let matches = identities.filter { commonName($0) == wanted }
    guard matches.count == 1, let identity = matches.first else {
        fail("\(matches.count) identities have the common name \"\(wanted)\"; exactly 1 is required")
    }
    var created: CMSEncoder?
    guard CMSEncoderCreate(&created) == errSecSuccess, let encoder = created else { fail("CMSEncoderCreate failed") }
    var rc = CMSEncoderAddSigners(encoder, identity)
    guard rc == errSecSuccess else { fail("CMSEncoderAddSigners failed (OSStatus \(rc))") }
    rc = CMSEncoderSetSignerAlgorithm(encoder, kCMSEncoderDigestAlgorithmSHA256)
    guard rc == errSecSuccess else { fail("CMSEncoderSetSignerAlgorithm failed (OSStatus \(rc))") }
    rc = CMSEncoderSetHasDetachedContent(encoder, false)
    guard rc == errSecSuccess else { fail("CMSEncoderSetHasDetachedContent failed (OSStatus \(rc))") }
    rc = CMSEncoderSetCertificateChainMode(encoder, .chainWithRootOrFail)
    guard rc == errSecSuccess else { fail("CMSEncoderSetCertificateChainMode failed (OSStatus \(rc))") }
    rc = content.withUnsafeBytes { CMSEncoderUpdateContent(encoder, $0.baseAddress!, $0.count) }
    guard rc == errSecSuccess else { fail("CMSEncoderUpdateContent failed (OSStatus \(rc))") }
    var encoded: CFData?
    rc = CMSEncoderCopyEncodedContent(encoder, &encoded)
    guard rc == errSecSuccess, let encoded else { fail("CMSEncoderCopyEncodedContent failed (OSStatus \(rc))") }
    let bytes = Array(encoded as Data)
    var i = 0
    let root = parse(bytes, &i)
    guard i == bytes.count else { fail("trailing bytes after the encoder's output") }
    write(root.normalized().encoded(), output)
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "sign" where args.count == 4:
    sign(commonName: args[1], args[2], args[3])
case "normalize" where args.count == 3:
    write(load(args[1]).normalized().encoded(), args[2])
case "inspect" where args.count == 2:
    inspect(args[1])
case "reply-status" where args.count == 2:
    replyStatus(args[1])
case "imprint" where args.count == 2:
    imprint(args[1])
default:
    fail("usage: sign-index.swift sign|normalize|inspect|reply-status|imprint ...")
}
