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

/// ReleaseIndexWriter writes the stable release index document
/// (`k3sm-release-index/v1`) from the release's own values. It is the
/// inverse of `ReleaseIndex.parse(_:expected: .stable)`: every input is
/// checked with the decoder's grammar, in the decoder's order, and refused
/// with the decoder's error; the fields the contract fixes (`schema`,
/// `context`, `app.bundleID`, `app.shortVersion`, `app.image.url`) are
/// derived, never taken. The bytes are the canonical form k3sm's golden
/// pins: Go's `json.MarshalIndent(ix, "", "  ")` in the schema's key order,
/// then one newline. As a last check the writer reads its own output back
/// with the decoder's strict scanner and key tree and refuses to return a
/// document that is over the byte cap or does not read back, key for key,
/// to the checked values. It does not call `parse`: the signature verifier
/// stays the one caller of the decoder's entry point, and the tests hold
/// that `parse` accepts every document the writer returns.
///
/// It writes no signature; the document is signed after it is written.
public enum ReleaseIndexWriter {
    /// The release's values. The image and archive names are taken, not
    /// derived, so a release step that built a differently named asset is
    /// refused rather than silently renamed.
    public struct Input: Equatable, Sendable {
        /// `vMAJOR.MINOR.PATCH`, a final release tag.
        public var tag: String
        /// `YYYY-MM-DDTHH:MM:SSZ`, UTC, whole seconds.
        public var issuedAt: String
        /// `MAJOR[.MINOR[.PATCH]]`.
        public var minimumMacOS: String
        /// A final release tag at or below `tag`.
        public var minimumSupportedTag: String
        /// `k3sm_<version>_darwin_arm64.dmg`.
        public var imageName: String
        /// The image's lowercase hex sha256.
        public var imageSHA256: String
        /// The image's size in bytes, 1 to `ReleaseIndex.maxImageBytes`.
        public var imageSize: Int64
        /// `k3sm_<version>_darwin_arm64.tar.gz`.
        public var archiveName: String
        /// The archive's lowercase hex sha256, the digest the app bundle seals.
        public var archiveSHA256: String
        /// The lowercase hex sha256 of the build set's PAYLOAD-SHA256 manifest.
        public var payloadManifestSHA256: String

        public init(
            tag: String, issuedAt: String, minimumMacOS: String, minimumSupportedTag: String,
            imageName: String, imageSHA256: String, imageSize: Int64,
            archiveName: String, archiveSHA256: String, payloadManifestSHA256: String
        ) {
            self.tag = tag
            self.issuedAt = issuedAt
            self.minimumMacOS = minimumMacOS
            self.minimumSupportedTag = minimumSupportedTag
            self.imageName = imageName
            self.imageSHA256 = imageSHA256
            self.imageSize = imageSize
            self.archiveName = archiveName
            self.archiveSHA256 = archiveSHA256
            self.payloadManifestSHA256 = payloadManifestSHA256
        }
    }

    /// The canonical bytes of the stable document for `input`, or the
    /// decoder's reason for refusing it.
    public static func document(_ input: Input) throws(ReleaseIndexError) -> Data {
        let ix = try index(input)
        let raw = Data(encode(ix).utf8)
        guard raw.count <= ReleaseIndex.maxBytes else { throw .tooLarge(raw.count) }
        var scanner = StrictJSONScanner(Array(raw))
        let back = try scanner.document(keys: ReleaseIndex.schemaKeys)
        try scanner.end()
        guard back == tree(ix) else { throw .invalidDocument("the written document does not read back to its inputs") }
        return raw
    }

    /// The document's values as the strict scanner reads them.
    static func tree(_ ix: ReleaseIndex) -> [JSONKey: JSONValue] {
        func object(_ members: [String: JSONValue]) -> JSONValue {
            .object(Dictionary(uniqueKeysWithValues: members.map { (Array($0.key.utf8), $0.value) }))
        }
        let im = ix.app.image
        let root = object([
            "schema": .string(ix.schema), "context": .string(ix.context), "issuedAt": .string(ix.issuedAt),
            "tag": .string(ix.tag), "minimumMacOS": .string(ix.minimumMacOS),
            "minimumSupportedTag": .string(ix.minimumSupportedTag),
            "app": object([
                "bundleID": .string(ix.app.bundleID), "shortVersion": .string(ix.app.shortVersion),
                "image": object([
                    "name": .string(im.name), "url": .string(im.url), "sha256": .string(im.sha256),
                    "size": .number(String(im.size), isInteger: true),
                ]),
            ]),
            "k3sm": object([
                "archive": .string(ix.k3sm.archive), "archiveSHA256": .string(ix.k3sm.archiveSHA256),
                "payloadManifestSHA256": .string(ix.k3sm.payloadManifestSHA256),
            ]),
        ])
        guard case .object(let members) = root else { return [:] }
        return members
    }

    /// The checked document `input` names, in the decoder's check order.
    static func index(_ input: Input) throws(ReleaseIndexError) -> ReleaseIndex {
        let tag = input.tag
        guard ReleaseIndex.isFinalTag(tag), let version = SemanticVersion(tag), version.prerelease.isEmpty else {
            throw .tag
        }
        guard ReleaseIndex.isMacOSVersion(input.minimumMacOS) else { throw .minimumMacOS }
        guard ReleaseIndex.isFinalTag(input.minimumSupportedTag), let minimum = SemanticVersion(input.minimumSupportedTag),
              minimum.prerelease.isEmpty
        else { throw .minimumSupportedTag }
        guard !(version < minimum) else { throw .minimumSupportedTagAboveTag(input.minimumSupportedTag, tag) }
        guard ReleaseIndex.isIssuedAt(input.issuedAt) else { throw .issuedAt }
        // A final tag has no hyphen, so the version and the core are one.
        let full = String(tag.dropFirst())
        guard ReleaseIndex.same(input.imageName, "k3sm_" + full + "_darwin_arm64.dmg") else { throw .imageName(full) }
        guard ReleaseIndex.isSHA256Hex(input.imageSHA256) else { throw .imageSHA256 }
        guard input.imageSize >= 1, input.imageSize <= ReleaseIndex.maxImageBytes else { throw .imageSize(input.imageSize) }
        guard ReleaseIndex.same(input.archiveName, "k3sm_" + full + "_darwin_arm64.tar.gz") else { throw .archive(full) }
        guard ReleaseIndex.isSHA256Hex(input.archiveSHA256) else { throw .archiveSHA256 }
        guard ReleaseIndex.isSHA256Hex(input.payloadManifestSHA256) else { throw .payloadManifestSHA256 }
        return ReleaseIndex(
            schema: ReleaseIndex.schema,
            context: ReleaseIndex.context,
            issuedAt: input.issuedAt,
            tag: tag,
            version: version,
            minimumMacOS: input.minimumMacOS,
            minimumSupportedTag: input.minimumSupportedTag,
            app: ReleaseIndex.App(
                bundleID: ReleaseIndex.bundleID,
                shortVersion: full,
                image: ReleaseIndex.Image(
                    name: input.imageName,
                    url: ReleaseIndex.downloadURL(tag: tag, name: input.imageName),
                    sha256: input.imageSHA256,
                    size: input.imageSize)),
            k3sm: ReleaseIndex.K3sm(
                archive: input.archiveName,
                archiveSHA256: input.archiveSHA256,
                payloadManifestSHA256: input.payloadManifestSHA256))
    }

    /// k3sm's field order and indentation (`ReleaseIndex` and its nested
    /// types in `pkg/update/releaseindex.go`), two spaces a level, `": "`
    /// after each key, and a final newline.
    static func encode(_ ix: ReleaseIndex) -> String {
        let im = ix.app.image
        return """
            {
              "schema": \(quote(ix.schema)),
              "context": \(quote(ix.context)),
              "issuedAt": \(quote(ix.issuedAt)),
              "tag": \(quote(ix.tag)),
              "minimumMacOS": \(quote(ix.minimumMacOS)),
              "minimumSupportedTag": \(quote(ix.minimumSupportedTag)),
              "app": {
                "bundleID": \(quote(ix.app.bundleID)),
                "shortVersion": \(quote(ix.app.shortVersion)),
                "image": {
                  "name": \(quote(im.name)),
                  "url": \(quote(im.url)),
                  "sha256": \(quote(im.sha256)),
                  "size": \(im.size)
                }
              },
              "k3sm": {
                "archive": \(quote(ix.k3sm.archive)),
                "archiveSHA256": \(quote(ix.k3sm.archiveSHA256)),
                "payloadManifestSHA256": \(quote(ix.k3sm.payloadManifestSHA256))
              }
            }

            """
    }

    /// A JSON string literal as Go's encoder writes it: `"` and `\` escaped,
    /// the short escapes for \n \r \t, `\u00XX` for other control
    /// characters, and `<`, `>`, `&`, U+2028 and U+2029 as `\uXXXX`. Every
    /// field the grammar accepts is plain ASCII, so none of this fires on a
    /// document the decoder takes; it keeps the output well-formed regardless.
    static func quote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00..<0x20, 0x3C, 0x3E, 0x26, 0x2028, 0x2029:
                out += "\\u" + String(format: "%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

// MARK: - The release tool's command line

extension ReleaseIndexWriter {
    /// The `k3sm-write-index` command line: every flag once, each with its
    /// value as the next argument, nothing else.
    public struct Arguments: Equatable, Sendable {
        public var tag: String
        public var issuedAt: String
        public var minimumMacOS: String
        public var minimumSupportedTag: String
        /// The disk image file, hashed and sized by the tool.
        public var imagePath: String
        public var archiveName: String
        public var archiveSHA256: String
        public var payloadManifestSHA256: String
        /// The file the document is written to; it must not exist.
        public var outPath: String

        /// The flags, in the order the usage line names them.
        public static let flags = [
            "--tag", "--issued-at", "--minimum-macos", "--minimum-supported-tag", "--image",
            "--archive-name", "--archive-sha256", "--payload-manifest-sha256", "--out",
        ]

        public static let usage = "usage: k3sm-write-index " + flags.map { "\($0) <value>" }.joined(separator: " ")

        /// The arguments after the program name, or why they are refused.
        public static func parse(_ argv: [String]) throws(ArgumentsError) -> Arguments {
            var values: [String: String] = [:]
            var i = 0
            while i < argv.count {
                let flag = argv[i]
                guard flags.contains(flag) else { throw .unknown(flag) }
                guard values[flag] == nil else { throw .repeated(flag) }
                guard i + 1 < argv.count else { throw .missingValue(flag) }
                let value = argv[i + 1]
                guard !value.isEmpty, !flags.contains(value) else { throw .missingValue(flag) }
                values[flag] = value
                i += 2
            }
            if let absent = flags.first(where: { values[$0] == nil }) { throw .missing(absent) }
            func v(_ f: String) -> String { values[f] ?? "" }
            return Arguments(
                tag: v("--tag"), issuedAt: v("--issued-at"), minimumMacOS: v("--minimum-macos"),
                minimumSupportedTag: v("--minimum-supported-tag"), imagePath: v("--image"),
                archiveName: v("--archive-name"), archiveSHA256: v("--archive-sha256"),
                payloadManifestSHA256: v("--payload-manifest-sha256"), outPath: v("--out"))
        }

        /// The writer's input, with the image's name taken from its file
        /// name and its digest and size as the tool measured them.
        public func input(imageSHA256: String, imageSize: Int64) -> Input {
            Input(
                tag: tag, issuedAt: issuedAt, minimumMacOS: minimumMacOS, minimumSupportedTag: minimumSupportedTag,
                imageName: (imagePath as NSString).lastPathComponent, imageSHA256: imageSHA256, imageSize: imageSize,
                archiveName: archiveName, archiveSHA256: archiveSHA256, payloadManifestSHA256: payloadManifestSHA256)
        }
    }

    /// Why a `k3sm-write-index` command line was refused.
    public enum ArgumentsError: Error, Equatable, Sendable, CustomStringConvertible {
        case unknown(String)
        case repeated(String)
        case missingValue(String)
        case missing(String)

        public var description: String {
            switch self {
            case .unknown(let a): "unknown argument \(StatusDisplay.clip(a))"
            case .repeated(let f): "\(f) is given more than once"
            case .missingValue(let f): "\(f) has no value"
            case .missing(let f): "\(f) is required"
            }
        }
    }
}
