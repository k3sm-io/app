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

import CryptoKit
import Foundation

@_spi(ReleaseTool) import K3smInstall
import K3smStatus

/// VerifyIndexTool is `k3sm-verify-index`: the release step's check of a
/// signed release index with the verifier the app ships. It builds that
/// verifier only through `ReleaseIndexVerifier.forTeam` (the one caller of
/// that release-tool SPI), which differs from `pinned` in where the Team ID
/// comes from and in nothing else, and runs `verified(p7m:expected:)` on the
/// file: no check is skipped, relaxed or added. It signs nothing, reads no
/// keychain and makes no network request of its own (the system's trust
/// evaluation may ask Apple's OCSP responder, as it does for the app).
///
/// An accepted run proves only that the file is a well-signed index of the
/// asked kind for the named team. The caller binds it to the release it is
/// publishing: it passes the same Team ID it stamps into the app, compares
/// the printed `tag`, `issuedAt` and `p7m.sha256` with that release (or
/// passes `--expect-tag`), and never pipes the tool's output without
/// `pipefail`, which would hide the exit code.
///
/// `main.swift` only calls `run(_:)` and exits with its code, so the tests
/// run the tool's whole logic without spawning it. `run(arguments:verifier:)`
/// is the tests' seam for injected roots and clock; no command-line word
/// reaches it.
enum VerifyIndexTool {
    static let usage = """
        usage: k3sm-verify-index --team-id <ID> --kind stable|candidate [--tag <tag>] [--expect-tag <tag>] [--] <file.p7m>
          --team-id     the Team ID the release stamps into the app; pass the same one
          --tag         the tag a candidate index must carry (candidate only)
          --expect-tag  refuse unless the decoded tag is this one (either kind)
        Compare the printed tag, issuedAt and p7m.sha256 with the release being
        published. Never pipe this tool without pipefail: the exit code is the verdict.
        """

    /// The exit codes: accepted, refused by the verifier, a usage error.
    enum Exit: Int32 {
        case accepted = 0
        case refused = 1
        case usage = 2
    }

    /// What one run prints and how it exits.
    struct Outcome: Equatable {
        let exit: Exit
        let stdout: [String]
        let stderr: [String]
    }

    /// A parsed command line.
    struct Request: Equatable {
        let path: String
        let teamID: TeamID
        let kind: ReleaseIndexKind
        /// The tag the decoded index must carry, whichever kind.
        let expectTag: String?

        init(path: String, teamID: TeamID, kind: ReleaseIndexKind, expectTag: String? = nil) {
            self.path = path
            self.teamID = teamID
            self.kind = kind
            self.expectTag = expectTag
        }
    }

    /// The command line, or the usage error it makes. `--tag` is required
    /// with `--kind candidate` (the verifier holds a candidate to the tag
    /// asked for) and refused with `--kind stable`, whose verification takes
    /// no tag. `--expect-tag` is valid with either kind. `--` ends the
    /// options: every later word is the file.
    static func parse(_ arguments: [String]) -> Result<Request, UsageError> {
        var path: String?
        var options: [String: String] = [:]
        var rest = arguments[...]
        var optionsEnded = false
        while let word = rest.popFirst() {
            if !optionsEnded {
                switch word {
                case "--":
                    optionsEnded = true
                    continue
                case "--team-id", "--kind", "--tag", "--expect-tag":
                    guard let value = rest.popFirst() else { return .failure(UsageError("\(word) needs a value")) }
                    guard options[word] == nil else { return .failure(UsageError("\(word) given twice")) }
                    options[word] = value
                    continue
                default:
                    guard !word.hasPrefix("-") else { return .failure(UsageError("unknown option \(printable(word))")) }
                }
            }
            guard path == nil else { return .failure(UsageError("more than one file")) }
            path = word
        }
        guard let path, !path.isEmpty else { return .failure(UsageError("no file named")) }
        guard let team = options["--team-id"] else { return .failure(UsageError("--team-id is required")) }
        guard let teamID = TeamID(team) else {
            return .failure(UsageError("--team-id \(printable(team)) is not a Team ID (ten characters, A-Z and 0-9)"))
        }
        let kind: ReleaseIndexKind
        switch (options["--kind"], options["--tag"]) {
        case (nil, _):
            return .failure(UsageError("--kind is required"))
        case ("stable"?, nil):
            kind = .stable
        case ("stable"?, .some):
            return .failure(UsageError("--tag is only for --kind candidate"))
        case ("candidate"?, let tag?):
            kind = .candidate(tag: tag)
        case ("candidate"?, nil):
            return .failure(UsageError("--kind candidate needs --tag"))
        case (let other?, _):
            return .failure(UsageError("--kind \(printable(other)) is not stable or candidate"))
        }
        return .success(Request(path: path, teamID: teamID, kind: kind, expectTag: options["--expect-tag"]))
    }

    struct UsageError: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// One run with the shipped verifier for the named team: the only entry
    /// `main.swift` calls.
    static func run(_ arguments: [String]) -> Outcome {
        run(arguments: arguments, verifier: ReleaseIndexVerifier.forTeam)
    }

    /// One run: parse, read the file under the verifier's size cap, verify
    /// with the verifier `verifier` builds for the named team, hold the
    /// decoded tag to `--expect-tag`, and report, with the sha256 of the
    /// exact bytes verified. The tests' seam: `verifier` is
    /// `ReleaseIndexVerifier.forTeam` except under test.
    static func run(arguments: [String], verifier: (TeamID) -> ReleaseIndexVerifier) -> Outcome {
        let request: Request
        switch parse(arguments) {
        case .failure(let error):
            return Outcome(exit: .usage, stdout: [], stderr: ["k3sm-verify-index: \(error.message)", usage])
        case .success(let parsed):
            request = parsed
        }
        let p7m: Data
        let verified: ReleaseIndexVerifier.VerifiedReleaseIndex
        do throws(ReleaseIndexVerifierError) {
            p7m = try read(request.path)
            verified = try verifier(request.teamID).verified(p7m: p7m, expected: request.kind)
        } catch {
            return Outcome(exit: .refused, stdout: [], stderr: [refusal(error)])
        }
        if let want = request.expectTag, verified.index.tag != want {
            return Outcome(exit: .refused, stdout: [], stderr: [tagRefusal(got: verified.index.tag, want: want)])
        }
        return Outcome(exit: .accepted, stdout: lines(verified, p7m: p7m), stderr: [])
    }

    /// The file's bytes, read through the verifier's bounded read. The file
    /// is opened without following a final symlink (and without blocking on
    /// a FIFO) and must be a regular file; anything else is unreadable.
    static func read(_ path: String) throws(ReleaseIndexVerifierError) -> Data {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw .unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw .unreadable }
        return try ReleaseIndexVerifier.read(from: handle)
    }

    /// The refusal line: the step that refused, then its reason.
    static func refusal(_ error: ReleaseIndexVerifierError) -> String {
        "REFUSE: \(step(error)): \(printable(error.description))"
    }

    /// The refusal line for a verified index whose tag is not `--expect-tag`.
    static func tagRefusal(got: String, want: String) -> String {
        "REFUSE: tag: the signed index's tag is \(printable(got)), not the expected \(printable(want))"
    }

    /// The verifier step a refusal comes from, one fixed word per case.
    static func step(_ error: ReleaseIndexVerifierError) -> String {
        switch error {
        case .tooLarge: "size"
        case .unreadable: "read"
        case .decode: "decode"
        case .encrypted: "encrypted"
        case .contentType: "content-type"
        case .noContent: "content"
        case .signerCount: "signer-count"
        case .signerStatus: "signature"
        case .timestamp: "timestamp"
        case .timestampAuthority: "timestamp-authority"
        case .timestampInFuture: "timestamp-future"
        case .chainUntrusted: "chain"
        case .anchor: "anchor"
        case .intermediateMarker: "intermediate-marker"
        case .leafMarker: "leaf-marker"
        case .codeSigningUsage: "code-signing-usage"
        case .teamOU: "team-ou"
        case .chainLength: "chain-length"
        case .index: "index"
        }
    }

    /// One line per decoded field of an accepted index, in a fixed order,
    /// then the sha256 of `p7m`, the exact bytes that were verified.
    static func lines(_ verified: ReleaseIndexVerifier.VerifiedReleaseIndex, p7m: Data) -> [String] {
        let index = verified.index
        let fields: [(String, String)] = [
            ("tag", index.tag),
            ("issuedAt", index.issuedAt),
            ("signedAt", timestamp(verified.signedAt)),
            ("minimumSupportedTag", index.minimumSupportedTag),
            ("image.name", index.app.image.name),
            ("image.sha256", index.app.image.sha256),
            ("image.size", String(index.app.image.size)),
            ("archive.name", index.k3sm.archive),
            ("archive.sha256", index.k3sm.archiveSHA256),
            ("payloadManifest.sha256", index.k3sm.payloadManifestSHA256),
            ("p7m.sha256", sha256(p7m)),
        ]
        return fields.map { "\($0.0): \(printable($0.1))" }
    }

    /// The lowercase hex sha256 of `data`.
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A UTC RFC 3339 time, to the second.
    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    /// `text` with every control character, and anything outside printable
    /// ASCII, written as `?`, so a value never moves the terminal or starts a
    /// line of its own.
    static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { (0x20..<0x7F).contains($0.value) ? $0 : "?" }))
    }
}
