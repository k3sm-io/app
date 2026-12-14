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
import Security
import Testing

@testable import K3smInstall
import K3smStatus
@testable import K3smVerifyIndex

/// `k3sm-verify-index` and the factory it builds its verifier with,
/// `ReleaseIndexVerifier.forTeam`, run against the signed fixtures. The tool's
/// logic runs through `VerifyIndexTool.run`, the one call its `main.swift`
/// makes, so nothing is spawned.
@Suite("k3sm-verify-index")
struct VerifyIndexToolTests {
    static let team = TeamID("ABCDE12345")!
    static let candidateTag = "v0.3.0-rc.2"

    static func path(_ directory: String, _ name: String) throws -> String {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/\(directory)") else {
            throw ReleaseIndexVerifierTests.FixtureMissing(name: name)
        }
        return url.path
    }

    static func cms(_ name: String) throws -> String { try path("release-index-cms", name) }
    static func kinds(_ name: String) throws -> String { try path("test-only-signed-kinds", name) }

    /// Every signed fixture: the refusal corpus and the test-only signed kinds.
    static func corpus() throws -> [String] {
        var all: [String] = []
        for directory in ["release-index-cms", "test-only-signed-kinds"] {
            let probe = try path(directory, "SHA256SUMS")
            let dir = URL(fileURLWithPath: probe).deletingLastPathComponent()
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".p7m") }.sorted()
            all += names.map { dir.appendingPathComponent($0).path }
        }
        return all
    }

    static func refusal(_ verifier: ReleaseIndexVerifier, _ p7m: Data, _ kind: ReleaseIndexKind) -> ReleaseIndexVerifierError? {
        do {
            _ = try verifier.verified(p7m: p7m, expected: kind)
            return nil
        } catch {
            return error
        }
    }

    static func appleCertificates() -> [SecCertificate] {
        ReleaseIndexVerifier.appleRoots().compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
    }

    // MARK: the stopping condition

    /// Under Apple's roots the tool refuses, at the named step, the
    /// untimestamped index, every index a test authority timestamped, and the
    /// test-only signer's documents; and a wrong Team ID is refused, both end
    /// to end and at the leaf OU check once a chain is trusted.
    @Test func verifyIndexToolRefusesFixtures() throws {
        func refused(_ arguments: [String], step: String, _ want: ReleaseIndexVerifierError? = nil) {
            let outcome = VerifyIndexTool.run(arguments)
            #expect(outcome.exit == .refused, "\(arguments)")
            #expect(outcome.exit.rawValue == 1)
            #expect(outcome.stdout.isEmpty, "\(arguments)")
            #expect(outcome.stderr.count == 1, "\(arguments)")
            let line = outcome.stderr.first ?? ""
            #expect(line.hasPrefix("REFUSE: \(step): "), "\(arguments): \(line)")
            if let want {
                #expect(line == "REFUSE: \(step): \(want.description)", "\(arguments)")
            }
        }
        let stable = ["--team-id", Self.team.value, "--kind", "stable"]
        let candidate = ["--team-id", Self.team.value, "--kind", "candidate", "--tag", Self.candidateTag]

        // No timestamp: refused at the timestamp step, whichever kind is asked.
        refused([try Self.cms("index-untimestamped.p7m")] + stable, step: "timestamp", .timestamp(errSecTimestampMissing))
        refused([try Self.cms("index-untimestamped.p7m")] + candidate, step: "timestamp", .timestamp(errSecTimestampMissing))
        refused([try Self.cms("index-expired-leaf-untimestamped.p7m")] + stable, step: "timestamp", .timestamp(errSecTimestampMissing))

        // A test authority's timestamp: the decoder turns the signer status
        // invalid, so each is refused at the signature step.
        let invalid = ReleaseIndexVerifierError.signerStatus(CMSSignerStatus.invalidSignature.rawValue)
        for name in ["index-timestamped.p7m", "index-untrusted-timestamp.p7m", "index-moved-timestamp.p7m",
                     "index-expired-leaf-timestamped.p7m"] {
            refused([try Self.cms(name)] + stable, step: "signature", invalid)
        }

        // A real Apple timestamp over a test-only signer: the chain is not
        // Apple's, so each is refused at the chain step.
        refused([try Self.kinds("test-only-stable.p7m")] + stable, step: "chain")
        refused([try Self.kinds("test-only-candidate.p7m")] + candidate, step: "chain")

        // A wrong Team ID, end to end.
        let wrong = TeamID("ZYXWV98765")!
        refused([try Self.kinds("test-only-stable.p7m"), "--team-id", wrong.value, "--kind", "stable"], step: "chain")
        refused([try Self.cms("index-untimestamped.p7m"), "--team-id", wrong.value, "--kind", "stable"], step: "timestamp")

        // A wrong Team ID reaches the leaf OU check: `forTeam`'s policy,
        // under the test-only signer root (and Apple's timestamp roots), refuses
        // a document the right team's policy accepts.
        let root = try #require(SecCertificateCreateWithData(nil, try Data(contentsOf: URL(fileURLWithPath: try Self.kinds("test-only-root.cer"))) as CFData))
        func underTestRoot(_ team: TeamID) -> ReleaseIndexVerifier {
            ReleaseIndexVerifier(policy: ReleaseIndexVerifier.forTeam(team).policy, anchors: [root],
                                 timestampAnchors: Self.appleCertificates(), clock: { Date() })
        }
        let document = try Data(contentsOf: URL(fileURLWithPath: try Self.kinds("test-only-stable.p7m")))
        #expect(Self.refusal(underTestRoot(Self.team), document, .stable) == nil)
        let refusal = Self.refusal(underTestRoot(wrong), document, .stable)
        #expect(refusal == .teamOU)
        #expect(VerifyIndexTool.refusal(try #require(refusal)) == "REFUSE: team-ou: \(ReleaseIndexVerifierError.teamOU.description)")
    }

    // MARK: the factory

    /// `forTeam` builds what `pinned` builds, with the named team in place of
    /// the compiled pin: the same policy, Apple's roots for the chain and for
    /// the timestamp authority. In a release build, which pins a team, it is
    /// held to `pinned` itself.
    @Test func forTeamIsThePinnedConstructionForTheNamedTeam() throws {
        let verifier = ReleaseIndexVerifier.forTeam(Self.team)
        #expect(verifier.policy == AppUpdateTrust.indexSigner(teamID: Self.team))
        #expect(verifier.policy.checks == IndexSignerPolicy(teamID: Self.team).checks)
        guard case .apple = verifier.anchors else {
            Issue.record("the chain is not anchored at Apple's roots")
            return
        }
        guard case .apple = verifier.timestampAnchors else {
            Issue.record("the timestamp authority is not anchored at Apple's roots")
            return
        }
        let now = Date()
        #expect(abs(verifier.clock().timeIntervalSince(now)) < 60)
        if let pinned = ReleaseIndexVerifier.pinned, let team = TeamIDPin.teamID {
            let same = ReleaseIndexVerifier.forTeam(team)
            #expect(same.policy == pinned.policy)
            guard case .apple = pinned.anchors, case .apple = pinned.timestampAnchors else {
                Issue.record("pinned is not anchored at Apple's roots")
                return
            }
        }
    }

    /// The same verdict, case for case, from `forTeam` and from the shipped
    /// construction `pinned` makes (the same policy, Apple's roots for both,
    /// the real clock) on every signed fixture, under both kinds; and from
    /// `pinned` itself when this build pins a team.
    @Test func forTeamAndPinnedGiveTheSameVerdictsOnTheCorpus() throws {
        let apple = Self.appleCertificates()
        #expect(!apple.isEmpty)
        let shipped = ReleaseIndexVerifier(policy: AppUpdateTrust.indexSigner(teamID: Self.team), anchors: apple,
                                           timestampAnchors: apple, clock: { Date() })
        let factory = ReleaseIndexVerifier.forTeam(Self.team)
        let corpus = try Self.corpus()
        #expect(corpus.count >= 20, "the corpus was not found: \(corpus)")
        for file in corpus {
            let p7m = try Data(contentsOf: URL(fileURLWithPath: file))
            for kind in [ReleaseIndexKind.stable, .candidate(tag: Self.candidateTag)] {
                let got = Self.refusal(factory, p7m, kind)
                #expect(got != nil, "\(file) was accepted under Apple's roots")
                #expect(got == Self.refusal(shipped, p7m, kind), "\(file) \(kind)")
                if let pinned = ReleaseIndexVerifier.pinned, let team = TeamIDPin.teamID {
                    #expect(Self.refusal(ReleaseIndexVerifier.forTeam(team), p7m, kind) == Self.refusal(pinned, p7m, kind),
                            "\(file) \(kind)")
                }
            }
        }
    }

    // MARK: the command line

    @Test("usage errors exit 2", arguments: [
        [String](),
        ["f.p7m"],
        ["f.p7m", "--team-id", "ABCDE12345"],
        ["f.p7m", "--kind", "stable"],
        ["--team-id", "ABCDE12345", "--kind", "stable"],
        ["f.p7m", "--team-id", "abcde12345", "--kind", "stable"],
        ["f.p7m", "--team-id", "ABCDE1234", "--kind", "stable"],
        ["f.p7m", "--team-id", "ABCDE12345", "--kind", "beta"],
        ["f.p7m", "--team-id", "ABCDE12345", "--kind", "candidate"],
        ["f.p7m", "--team-id", "ABCDE12345", "--kind", "stable", "--tag", "v0.2.0"],
        ["f.p7m", "g.p7m", "--team-id", "ABCDE12345", "--kind", "stable"],
        ["f.p7m", "--team-id", "ABCDE12345", "--team-id", "ABCDE12345", "--kind", "stable"],
        ["f.p7m", "--team-id", "ABCDE12345", "--kind"],
        ["f.p7m", "--team-id", "ABCDE12345", "--kind", "stable", "--insecure"],
    ])
    func usageErrorsExitTwo(arguments: [String]) {
        let outcome = VerifyIndexTool.run(arguments)
        #expect(outcome.exit == .usage)
        #expect(outcome.exit.rawValue == 2)
        #expect(outcome.stdout.isEmpty)
        #expect(outcome.stderr.last == VerifyIndexTool.usage)
    }

    @Test func theCommandLineParsesEitherKind() throws {
        #expect(try VerifyIndexTool.parse(["a.p7m", "--team-id", "ABCDE12345", "--kind", "stable"]).get()
            == .init(path: "a.p7m", teamID: Self.team, kind: .stable))
        #expect(try VerifyIndexTool.parse(["--kind", "candidate", "--tag", "v0.3.0-rc.2", "--team-id", "ABCDE12345", "a.p7m"]).get()
            == .init(path: "a.p7m", teamID: Self.team, kind: .candidate(tag: "v0.3.0-rc.2")))
    }

    @Test func anUnreadableFileIsRefusedAtTheReadStep() {
        let outcome = VerifyIndexTool.run(["/nonexistent/idxv-missing.p7m", "--team-id", "ABCDE12345", "--kind", "stable"])
        #expect(outcome.exit == .refused)
        #expect(outcome.stderr == ["REFUSE: read: \(ReleaseIndexVerifierError.unreadable.description)"])
    }

    @Test func anOversizedFileIsRefusedAtTheSizeStep() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("idxv-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("big.p7m")
        try Data(count: ReleaseIndexVerifier.maxSignedBytes * 2).write(to: file)
        let outcome = VerifyIndexTool.run([file.path, "--team-id", "ABCDE12345", "--kind", "stable"])
        #expect(outcome.exit == .refused)
        #expect(outcome.stderr == [VerifyIndexTool.refusal(.tooLarge(ReleaseIndexVerifier.maxSignedBytes + 1))])
        #expect(outcome.stderr.first?.hasPrefix("REFUSE: size: ") == true)
    }

    // MARK: the accepted output

    /// An index the verifier accepted (under the test-only signer root, as no
    /// fixture can be accepted under Apple's) prints one line per field, in
    /// order.
    @Test func anAcceptedIndexPrintsOneLinePerField() throws {
        let root = try #require(SecCertificateCreateWithData(nil, try Data(contentsOf: URL(fileURLWithPath: try Self.kinds("test-only-root.cer"))) as CFData))
        let verifier = ReleaseIndexVerifier(policy: IndexSignerPolicy(teamID: Self.team), anchors: [root],
                                            timestampAnchors: Self.appleCertificates(), clock: { Date() })
        let document = try Data(contentsOf: URL(fileURLWithPath: try Self.kinds("test-only-stable.p7m")))
        let verified = try verifier.verified(p7m: document, expected: .stable)
        let index = verified.index
        #expect(VerifyIndexTool.lines(verified) == [
            "tag: \(index.tag)",
            "issuedAt: \(index.issuedAt)",
            "signedAt: \(VerifyIndexTool.timestamp(verified.signedAt))",
            "minimumSupportedTag: \(index.minimumSupportedTag)",
            "image.name: \(index.app.image.name)",
            "image.sha256: \(index.app.image.sha256)",
            "image.size: \(index.app.image.size)",
            "archive.name: \(index.k3sm.archive)",
            "archive.sha256: \(index.k3sm.archiveSHA256)",
            "payloadManifest.sha256: \(index.k3sm.payloadManifestSHA256)",
        ])
        #expect(VerifyIndexTool.timestamp(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00Z")
    }

    @Test func outputIsPrintableASCII() {
        #expect(VerifyIndexTool.printable("a\u{1B}[2Jb\nc\u{00E9}") == "a?[2Jb?c?")
    }
}
