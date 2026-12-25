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

import Foundation
import Testing

@testable import K3smStatus

/// k3sm's golden stable document, vendored byte for byte.
private func goldenIndex() throws -> Data {
    guard let dir = Bundle.module.url(forResource: "release-index", withExtension: nil, subdirectory: "Fixtures") else {
        throw FixtureError.missing("release-index")
    }
    return try Data(contentsOf: dir.appendingPathComponent("index.json"))
}

/// The golden's own values, as the release step would pass them.
private let goldenInput = ReleaseIndexWriter.Input(
    tag: "v0.2.0",
    issuedAt: "2026-11-02T18:04:11Z",
    minimumMacOS: "26.0",
    minimumSupportedTag: "v0.1.0",
    imageName: "k3sm_0.2.0_darwin_arm64.dmg",
    imageSHA256: "6105d6cc76af400325e94d588ce511be5bfdbb73b437dc51eca43917d7a43e3d",
    imageSize: 123_456_789,
    archiveName: "k3sm_0.2.0_darwin_arm64.tar.gz",
    archiveSHA256: "0eb3e36bfb24dcd9bb1d1bece1531216b59539a8fde17ee80224af0653c92aa3",
    payloadManifestSHA256: "05b3abf2579a5eb66403cd78be557fd860633a1fe2103c7642030defe32c657f")

@Suite("release index writer")
struct ReleaseIndexWriterTests {
    /// The writer's output decodes to exactly its inputs with the derived
    /// fields filled in, and given the golden's values it writes the golden's
    /// bytes, so the writer, k3sm's encoder and both decoders agree.
    @Test func releaseIndexWriterRoundTripsThroughDecoder() throws {
        let gold = try goldenIndex()
        let written = try ReleaseIndexWriter.document(goldenInput)
        #expect(written == gold, "the writer does not reproduce k3sm's golden:\n\(String(decoding: written, as: UTF8.self))")
        #expect(try ReleaseIndex.parse(written, expected: .stable) == ReleaseIndex.parse(gold, expected: .stable))

        var other = goldenInput
        other.tag = "v10.0.123"
        other.issuedAt = "2028-02-29T23:59:59Z"
        other.minimumMacOS = "26"
        other.minimumSupportedTag = "v10.0.123"
        other.imageName = "k3sm_10.0.123_darwin_arm64.dmg"
        other.archiveName = "k3sm_10.0.123_darwin_arm64.tar.gz"
        for size in [Int64(1), ReleaseIndex.maxImageBytes] {
            other.imageSize = size
            for input in [goldenInput, other] {
                let ix = try ReleaseIndex.parse(try ReleaseIndexWriter.document(input), expected: .stable)
                let full = String(input.tag.dropFirst())
                #expect(ix.schema == ReleaseIndex.schema)
                #expect(ix.context == ReleaseIndex.context)
                #expect(ix.tag == input.tag)
                #expect(ix.version == SemanticVersion(full))
                #expect(ix.issuedAt == input.issuedAt)
                #expect(ix.minimumMacOS == input.minimumMacOS)
                #expect(ix.minimumSupportedTag == input.minimumSupportedTag)
                #expect(ix.app.bundleID == "io.k3sm.app")
                #expect(ix.app.shortVersion == full)
                #expect(ix.app.image.name == input.imageName)
                #expect(ix.app.image.url == "https://github.com/k3sm-io/k3sm/releases/download/\(input.tag)/\(input.imageName)")
                #expect(ix.app.image.sha256 == input.imageSHA256)
                #expect(ix.app.image.size == input.imageSize)
                #expect(ix.k3sm.archive == input.archiveName)
                #expect(ix.k3sm.archiveSHA256 == input.archiveSHA256)
                #expect(ix.k3sm.payloadManifestSHA256 == input.payloadManifestSHA256)
            }
        }
    }

    struct Refusal: CustomStringConvertible {
        let name: String
        let change: @Sendable (inout ReleaseIndexWriter.Input) -> Void
        let want: ReleaseIndexError
        var description: String { name }
    }

    /// Every class of value the decoder refuses, one or more cases each.
    static let refusals: [Refusal] = {
        func r(_ name: String, _ want: ReleaseIndexError, _ change: @escaping @Sendable (inout ReleaseIndexWriter.Input) -> Void) -> Refusal {
            Refusal(name: name, change: change, want: want)
        }
        let sha = String(repeating: "a", count: 64)
        return [
            r("tag without v", .tag) { $0.tag = "0.2.0" },
            r("tag with two parts", .tag) { $0.tag = "v0.2" },
            r("tag with a leading zero", .tag) { $0.tag = "v0.02.0" },
            r("tag with a candidate suffix", .tag) { $0.tag = "v0.2.0-rc.1" },
            r("tag with build metadata", .tag) { $0.tag = "v0.2.0+build.1" },
            r("empty tag", .tag) { $0.tag = "" },
            r("issuedAt with an offset", .issuedAt) { $0.issuedAt = "2026-11-02T18:04:11+00:00" },
            r("issuedAt with a fraction", .issuedAt) { $0.issuedAt = "2026-11-02T18:04:11.5Z" },
            r("issuedAt on an impossible date", .issuedAt) { $0.issuedAt = "2026-02-29T18:04:11Z" },
            r("issuedAt at hour 24", .issuedAt) { $0.issuedAt = "2026-11-02T24:00:00Z" },
            r("minimumMacOS a word", .minimumMacOS) { $0.minimumMacOS = "tahoe" },
            r("minimumMacOS four parts", .minimumMacOS) { $0.minimumMacOS = "26.0.0.0" },
            r("minimumMacOS a leading zero", .minimumMacOS) { $0.minimumMacOS = "026" },
            r("minimumMacOS empty", .minimumMacOS) { $0.minimumMacOS = "" },
            r("minimumSupportedTag a candidate", .minimumSupportedTag) { $0.minimumSupportedTag = "v0.1.0-rc.1" },
            r("minimumSupportedTag without v", .minimumSupportedTag) { $0.minimumSupportedTag = "0.1.0" },
            r("minimumSupportedTag empty", .minimumSupportedTag) { $0.minimumSupportedTag = "" },
            r("minimumSupportedTag above tag", .minimumSupportedTagAboveTag("v0.3.0", "v0.2.0")) { $0.minimumSupportedTag = "v0.3.0" },
            r("image name with the v", .imageName("0.2.0")) { $0.imageName = "k3sm_v0.2.0_darwin_arm64.dmg" },
            r("image name of another version", .imageName("0.2.0")) { $0.imageName = "k3sm_0.2.1_darwin_arm64.dmg" },
            r("image name of another arch", .imageName("0.2.0")) { $0.imageName = "k3sm_0.2.0_darwin_amd64.dmg" },
            r("image name with a path", .imageName("0.2.0")) { $0.imageName = "../k3sm_0.2.0_darwin_arm64.dmg" },
            r("image sha256 uppercase", .imageSHA256) { $0.imageSHA256 = String(repeating: "A", count: 64) },
            r("image sha256 short", .imageSHA256) { $0.imageSHA256 = String(sha.dropFirst()) },
            r("image sha256 long", .imageSHA256) { $0.imageSHA256 = sha + "a" },
            r("image size zero", .imageSize(0)) { $0.imageSize = 0 },
            r("image size negative", .imageSize(-1)) { $0.imageSize = -1 },
            r("image size over the cap", .imageSize(536_870_913)) { $0.imageSize = ReleaseIndex.maxImageBytes + 1 },
            r("archive name of another kind", .archive("0.2.0")) { $0.archiveName = "k3sm_0.2.0_darwin_arm64.tgz" },
            r("archive name of another version", .archive("0.2.0")) { $0.archiveName = "k3sm_0.3.0_darwin_arm64.tar.gz" },
            r("archive sha256 short", .archiveSHA256) { $0.archiveSHA256 = String(sha.dropFirst()) },
            r("archive sha256 not hex", .archiveSHA256) { $0.archiveSHA256 = String(repeating: "g", count: 64) },
            r("payload manifest sha256 empty", .payloadManifestSHA256) { $0.payloadManifestSHA256 = "" },
            r("payload manifest sha256 uppercase", .payloadManifestSHA256) { $0.payloadManifestSHA256 = String(repeating: "F", count: 64) },
        ]
    }()

    /// The writer refuses each bad value with the decoder's own error, and
    /// the same value written into a document unchecked is refused by the
    /// decoder for the same reason: the two draw the same line.
    @Test(arguments: refusals)
    func releaseIndexWriterRefusesWhatTheDecoderRefuses(_ c: Refusal) throws {
        var input = goldenInput
        c.change(&input)
        #expect(throws: c.want) { try ReleaseIndexWriter.document(input) }

        let full = String(input.tag.dropFirst())
        let unchecked = ReleaseIndex(
            schema: ReleaseIndex.schema, context: ReleaseIndex.context, issuedAt: input.issuedAt, tag: input.tag,
            version: SemanticVersion("0.0.0")!, minimumMacOS: input.minimumMacOS,
            minimumSupportedTag: input.minimumSupportedTag,
            app: .init(
                bundleID: ReleaseIndex.bundleID, shortVersion: full,
                image: .init(
                    name: input.imageName, url: ReleaseIndex.downloadURL(tag: input.tag, name: input.imageName),
                    sha256: input.imageSHA256, size: input.imageSize)),
            k3sm: .init(
                archive: input.archiveName, archiveSHA256: input.archiveSHA256,
                payloadManifestSHA256: input.payloadManifestSHA256))
        let raw = Data(ReleaseIndexWriter.encode(unchecked).utf8)
        #expect(throws: c.want) { try ReleaseIndex.parse(raw, expected: .stable) }
    }

    /// A string literal is written as Go's encoder writes it.
    @Test func releaseIndexWriterQuotesAsGoDoes() throws {
        let plain = "a\"b\\c\n\r\t\u{01}<>&\u{2028}\u{2029}é"
        let quoted = ReleaseIndexWriter.quote(plain)
        let want = "\"a\\\"b\\\\c\\n\\r\\t\\u0001\\u003c\\u003e\\u0026\\u2028\\u2029é\""
        #expect(Array(quoted.utf8) == Array(want.utf8), "got \(quoted.debugDescription)")
        let back = try JSONSerialization.jsonObject(with: Data(quoted.utf8), options: .fragmentsAllowed) as? String
        #expect(back.map { Array($0.unicodeScalars) } == Array(plain.unicodeScalars))
    }

    /// The tool's command line: every flag once with a value, nothing else.
    @Test func releaseIndexWriterArguments() throws {
        let full = [
            "--tag", "v0.2.0", "--issued-at", "2026-11-02T18:04:11Z", "--minimum-macos", "26.0",
            "--minimum-supported-tag", "v0.1.0", "--image", "/out/k3sm_0.2.0_darwin_arm64.dmg",
            "--archive-name", "k3sm_0.2.0_darwin_arm64.tar.gz", "--archive-sha256", goldenInput.archiveSHA256,
            "--payload-manifest-sha256", goldenInput.payloadManifestSHA256, "--out", "/out/index.json",
        ]
        let args = try ReleaseIndexWriter.Arguments.parse(full)
        #expect(args.imagePath == "/out/k3sm_0.2.0_darwin_arm64.dmg")
        #expect(args.outPath == "/out/index.json")
        #expect(args.input(imageSHA256: goldenInput.imageSHA256, imageSize: goldenInput.imageSize) == goldenInput)
        // Order does not matter.
        let pairs = stride(from: 0, to: full.count, by: 2).map { [full[$0], full[$0 + 1]] }
        #expect(try ReleaseIndexWriter.Arguments.parse(pairs.reversed().flatMap { $0 }) == args)

        #expect(throws: ReleaseIndexWriter.ArgumentsError.unknown("--force")) {
            try ReleaseIndexWriter.Arguments.parse(full + ["--force", "1"])
        }
        #expect(throws: ReleaseIndexWriter.ArgumentsError.unknown("stray")) {
            try ReleaseIndexWriter.Arguments.parse(["stray"] + full)
        }
        #expect(throws: ReleaseIndexWriter.ArgumentsError.repeated("--tag")) {
            try ReleaseIndexWriter.Arguments.parse(full + ["--tag", "v0.2.0"])
        }
        #expect(throws: ReleaseIndexWriter.ArgumentsError.missingValue("--out")) {
            try ReleaseIndexWriter.Arguments.parse(Array(full.dropLast()))
        }
        #expect(throws: ReleaseIndexWriter.ArgumentsError.missingValue("--tag")) {
            try ReleaseIndexWriter.Arguments.parse(["--tag", "--out"] + Array(full.dropFirst(2)))
        }
        #expect(throws: ReleaseIndexWriter.ArgumentsError.missingValue("--tag")) {
            try ReleaseIndexWriter.Arguments.parse(["--tag", ""] + Array(full.dropFirst(2)))
        }
        #expect(throws: ReleaseIndexWriter.ArgumentsError.missing("--out")) {
            try ReleaseIndexWriter.Arguments.parse(Array(full.dropLast(2)))
        }
        #expect(throws: ReleaseIndexWriter.ArgumentsError.missing("--tag")) {
            try ReleaseIndexWriter.Arguments.parse([])
        }
    }
}
