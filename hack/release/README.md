# Release scripts

These scripts turn a signed k3sm tree into the notarized disk image users
download, and publish it with the k3sm release. The signing identity and the
notary credential are held by a person, so a release always runs attended.

## The release: `release.sh`

`hack/release/release.sh` is the one entry for a full release. Run it
yourself, in a terminal, from a clean k3sm checkout at the release tag:

```sh
hack/release/release.sh --version vX.Y.Z --stage-dir <dir> \
  --cp-build <dir> --ldflags <flags> \
  --identity "Developer ID Application: <name> (<TEAMID>)" --team-id <TEAMID> \
  --notes-file <file> [--repo <owner/name>] [--k3sm-dir <k3sm checkout>] \
  [--minimum-macos <v> --minimum-supported-tag <tag>]
```

`--k3sm-dir` defaults to `../k3sm` beside this repo. A final release of
v0.3.0 or later carries a signed release index and needs
`--minimum-macos` (the index's `minimumMacOS`, `MAJOR[.MINOR[.PATCH]]`) and
`--minimum-supported-tag` (a final tag at or below `--version`); any other
release refuses both, and a release candidate carries no index from this
script. In order, it:

0. for a final release of v0.3.0 or later only, right after the checks that
   precede step 1 and before anything is signed: builds `k3sm-write-index`
   and `k3sm-verify-index` (`swift build -c release --product ...`, under
   the scrubbed environment), so a toolchain failure costs no notarization
   cycle; steps 7 and 9 run those binaries
1. runs the k3sm checkout's `hack/release/publish.sh --through-verify`,
   which stages, signs, verifies and packages the k3sm tree at
   `<stage-dir>`, then seals it
2. checks that the staged `k3sm` reports the tag's version, that the seal
   names the tag, and that the seal names the tree's `PAYLOAD-SHA256`
3. runs `hack/build-app.sh --version <x.y.z> --team-id <TEAMID> --payload
   <stage-dir> --payload-tag <tag> --payload-release <stage-dir>.seal
   <stage-dir>.app-build`; `x.y.z` is the tag's core version, so
   `vX.Y.Z-rc.N` builds `X.Y.Z`, and the exact tag goes into the app's
   `K3smPayloadTag`, so an rc app and the final app differ
4. checks every file under the app's `payload/` against the tree's
   `PAYLOAD-SHA256`: exactly the listed files and the manifest itself, byte
   for byte, and nothing else; then the app's version, bundle id and
   `K3smPayloadTag`, and its `payload.release`: exactly the tag, the seal's
   `tarball_sha256`, and a `payload_manifest_sha256` equal to the seal's and
   to the SHA-256 of the bundled `PAYLOAD-SHA256`
5. runs `sign-and-notarize.sh`, which signs, notarizes and staples the app,
   then builds, signs, notarizes and staples
   `<stage-dir>.app-build/k3sm_<version>_darwin_arm64.dmg`
6. checks the image: its exact name; `codesign` against the Developer ID
   requirement, `stapler validate` and `spctl`; then, mounted read-only, a
   root holding only `k3sm.app` and the `Applications` link (and at most a
   `.fseventsd` directory), the checks of
   step 4 again, the app's signature, staple and compiled Team ID pin, and no
   `K3smTeamID` in its `Info.plist`
7. for a final release of v0.3.0 or later (a release candidate and an
   earlier tag skip steps 0 and 7 to 9): `k3sm-write-index` writes the
   stable index document
   `<stage-dir>.index/k3sm_<version>_release-index.json` into a new private
   (0700) directory, from the tag, the current UTC second as `issuedAt`
   (taken once the image is final), the two minimums, the image (the writer
   hashes and sizes it), the archive `k3sm_<version>_darwin_arm64.tar.gz`
   with the seal's `tarball_sha256`, and the seal's
   `payload_manifest_sha256`
8. runs `hack/release/sign-index.sh --in <json> --out
   <stage-dir>.index/k3sm_<version>_release-index.p7m --identity <identity>
   --team-id <TEAMID>`. When that script is missing or not executable the run
   stops, naming it, before anything is signed or uploaded (it is checked
   before step 1)
9. runs `k3sm-verify-index <p7m> --team-id <TEAMID> --kind stable
   --expect-tag <tag>`, refuses on a non-zero exit, and refuses unless its
   printed `tag`, `issuedAt`, `minimumSupportedTag`, `image.name`,
   `image.sha256`, `image.size`, `archive.name`, `archive.sha256` and
   `payloadManifest.sha256` are exactly the values step 7 wrote (the two
   names those of the tag) and its `p7m.sha256` is the file's SHA-256.
   `minimumMacOS` is not compared, because the verifier does not print it
10. runs `publish.sh --upload --disk-image <the image>`, with `--release-index
   <the .p7m>` when steps 7 to 9 ran; immediately before that call it hashes
   the `.p7m` again with `shasum -a 256` and refuses (`index-mismatch`) when
   the file no longer has the `p7m.sha256` step 9 printed. `publish.sh` checks the seal, the tree, the
   image and the index again before the draft release, then verifies the
   draft and promotes it

`hack/release/release.sh --plan --version <tag>` prints `index_step=yes|no`
(yes exactly for a final release of v0.3.0 or later) and
`index_signer=present|missing` (whether `hack/release/sign-index.sh` exists
and is executable). It builds, signs and fetches nothing, and like the
rehearsal it runs in automated sessions.

Any failure stops the run before the upload. `publish.sh --upload` repeats
every image check itself, so the checks here fail early and with a clearer
message; they are not the only ones. After the release is promoted, check
what users download with `verify-release.sh <tag>` (below).

## The rehearsal: `release.sh --rehearsal`

The unsigned mode automated sessions and test machines use:

```sh
hack/release/release.sh --rehearsal --version vX.Y.Z \
  [--k3sm-dir <dir>] [--ldflags <flags>] [--out-dir <dir>] [--stub-payload] \
  [--minimum-macos <v>] [--minimum-supported-tag <tag>]
```

It runs the k3sm checkout's `hack/release/stage.sh` (ad-hoc signed, stamped
with the version), builds the app with `hack/build-app.sh --rehearsal` (bundle
id `io.k3sm.app.rehearsal`, no Team ID), builds the image with `make-dmg.sh`,
and runs the same payload and mount checks. In place of the signed checks
it requires an ad-hoc signature (`codesign -dv` reports `Signature=adhoc`, no
`Authority` and no Team ID) and no compiled Team ID stamp. Last, it writes
`k3sm_<version>_checksums.txt` beside the image, holding the image's line in
the release's checksums format (`<sha256>  <name>`), and runs
`verify-release.sh --image` on the two. For a final tag of v0.3.0 or later
it then builds `k3sm-write-index` and writes the stable index document into
`<out-dir>/index` for its shape only, from real values: the rehearsal
image's bytes (through a hard link under the release image name, removed
on every exit, an interrupt or `TERM` included), a tarball of the staged tree written beside it, and the tree's
`PAYLOAD-SHA256`; the minimums default to `Package.swift`'s macOS version
and the tag itself. It never calls `sign-index.sh` or `k3sm-verify-index`.
Every script it
starts runs under `env -i` with only `PATH`, `HOME`, `TMPDIR`,
`DEVELOPER_DIR` and the Go toolchain locations, so no identity, Team ID,
notary or keychain setting reaches them. The output is
`k3sm_<version>_darwin_arm64-unsigned.dmg` and its checksums file in a fresh
scratch directory outside the repository (or `--out-dir`).

Two rehearsals of the same tree give the same layout, the same app and the
same payload, but not the same image bytes: `hdiutil create` writes fresh
volume UUIDs and timestamps into every image. The image's sha256 is therefore
recorded per build, in the checksums file, and the image is checked by its
contents, never by comparing digests across builds.

The rehearsal has no path to `publish.sh`, `gh`, `sign-and-notarize.sh`,
`sign-index.sh`, `k3sm-verify-index` or a Developer ID signature. Its app pins no Team ID, so the app's root step
refuses to install from it; install the staged tree through the CLI instead
(`sudo <out-dir>/stage/k3sm install`).

## Checking a published release: `verify-release.sh`

```sh
hack/release/verify-release.sh vX.Y.Z [--repo <owner/name>] [--team-id <TEAMID>] \
  [--verify-index-tool <k3sm-verify-index>]
hack/release/verify-release.sh --image <file.dmg> --checksums <file> [--team-id <TEAMID>]
hack/release/verify-release.sh --stable-url [--repo <owner/name>]
hack/release/verify-release.sh --self-test [<k3sm.app>]
```

With a tag it downloads `k3sm_<version>_darwin_arm64.dmg` and
`k3sm_<version>_checksums.txt` from the release (https only, no credential)
into a fresh private temporary directory and checks, failing on any miss:

1. the image's exact name (a release is `k3sm_<version>_darwin_arm64.dmg`)
2. exactly one checksums line for it, whose sha256 matches the image's
3. the image's Developer ID signature (`codesign --verify --strict` against
   the Developer ID requirement, and `--team-id` when given), `spctl -a -t
   open --context context:primary-signature` and `stapler validate`
4. nothing is mounted unless 1 to 3 pass; `hdiutil verify` is not run, since
   the checksum already binds the bytes to the published line
5. mounted read-only without browsing: the volume name `k3sm`, a root holding
   exactly `k3sm.app` and an `Applications` symlink to `/Applications` (and
   at most a `.fseventsd` directory)
6. the app's bundle id, version, no `K3smTeamID` key in `Info.plist`,
   `codesign --verify --strict --deep`, and no file in the bundle with more
   than one link
7. for a release, the app's Developer ID team, staple and compiled Team ID pin

For a final tag of v0.3.0 or later, the releases that carry a signed release
index, it also downloads `k3sm_<version>_release-index.p7m` and its alias
`k3sm_release-index.p7m`, and after the checks above requires:

8. exactly one checksums line for each of the two names, with the same
   sha256, and each downloaded file hashing to it
9. the alias byte-equal to the versioned index
10. `k3sm-verify-index <index> --team-id <TEAMID> --kind stable --expect-tag
    <tag>` exiting 0. `--team-id` is required for such a tag; without it the
    run fails before any download. The verifier is built here with `swift
    build -c release --product k3sm-verify-index`, or `--verify-index-tool`
    names it
11. the printed `image.name`, `image.sha256` and `image.size` equal to the
    downloaded image's name, sha256 and size, `archive.name` and
    `archive.sha256` equal to the tarball's line in the checksums file, and
    `p7m.sha256` equal to the downloaded index's sha256

A release candidate and a tag below v0.3.0 carry no index and are checked as
before, with no verifier run.

`--stable-url` checks the latest release's stable link instead (network; the
self-test uses fixtures): the release carries both `k3sm_<version>_darwin_arm64.dmg`
and `k3sm_darwin_arm64.dmg`, the checksums file has exactly one line for each
with the same sha256, the release's asset digests match it, and a HEAD request
for `releases/latest/download/k3sm_darwin_arm64.dmg` redirects to that tag.
When the latest tag is v0.3.0 or later it also requires the index alias
`k3sm_release-index.p7m`, exactly one checksums line for it that its asset
digest matches, and a HEAD request for
`releases/latest/download/k3sm_release-index.p7m` redirecting to that tag's
alias.

Nothing is mounted until 1 to 3 pass. `--image` runs the same checks on a
local image; an image named `-unsigned.dmg` is a rehearsal and must instead be
unsigned with an ad-hoc app. `--self-test` builds real images, a good
rehearsal image and broken copies (wrong checksum, no `Applications` link, an
extra root entry, the wrong volume name, a modified app and more), and
checks that only the good one passes; the Developer ID branch runs with fake
`codesign`, `spctl` and `stapler`, and the release index checks with fixture
assets and a fake `k3sm-verify-index`. `hack/ci.sh` runs it around its rehearsal
app. The script signs, notarizes and uploads nothing.

## The pieces

- `hack/build-app.sh --version <x.y.z> --payload <tree> <outdir>` builds the
  app around a tree and writes the payload's SHA-256 manifest.
  `--payload-tag <tag>` stamps the exact tag as `K3smPayloadTag` in
  `Info.plist`, and `--payload-release <seal>` writes
  `Contents/Resources/payload.release` (the tag, `tarball_sha256` and
  `payload_manifest_sha256`) from the k3sm publish seal. Both are sealed by
  the bundle signature. The app reads the tag as the release it carries and
  as its own downgrade floor.
- `payload-release.sh check-tag <tag> <x.y.z>` and `payload-release.sh write
  <seal> <tag> <manifest> <out>` are the tag grammar and the record writer
  `build-app.sh` runs; the `release.sh` self-test runs them on fixtures.
- `sign-and-notarize.sh <k3sm.app> <out.dmg> <identity> <team-id>` checks the
  payload signatures and the Team ID pin, signs the app inside out, notarizes
  and staples it, then builds the disk image with `make-dmg.sh`, signs it,
  notarizes it and staples it, and prints its SHA-256. It signs every Mach-O
  file under `Contents/MacOS`, `Contents/Helpers` and `Contents/Frameworks`,
  found by its magic number rather than by name or extension, deepest first
  and the main executable last, and verifies each against the Developer ID
  requirement for the team right after signing it. A file that fails is named
  and the run stops before the bundle is sealed; the main executable is
  verified with the bundle, right after the seal. A nested bundle (a
  `.framework` or a helper `.app`) is not signed as a bundle, so the bundle's
  `--deep` check fails on one and stops the run. Before signing anything it
  stops, naming the cause, if a directory cannot be listed in full or a
  Mach-O file has more than one hard link.
- `sign-and-notarize.sh --self-test` builds a fixture bundle in a temporary
  directory with an extra executable in `Contents/MacOS` and checks, with
  ad-hoc signatures and a requirement they satisfy, that every Mach-O is found
  (and no script, text file, symlink or `Contents/Resources` file), that each
  signs and verifies, and that an extra executable left unsigned or with
  another signature fails the run by name, with codesign's reason. It also
  checks that an unreadable directory and a hard-linked executable stop the
  run before any file is signed. It needs no identity, notary profile or
  terminal. `hack/ci.sh` runs it.
- `sign-index.sh --in <index.json> --out <dir>/k3sm_<version>_release-index.p7m
  --identity "Developer ID Application: <name> (<TEAMID>)" --team-id <TEAMID>`
  signs the release index. It refuses unless `--in` is a regular file,
  `--out` does not exist, is named exactly `k3sm_<version>_release-index.p7m`
  and sits in a directory owned by the user with mode 0700 that holds no stale
  `.sign-index.*` temporary (it names one it finds; check and remove it), and
  the identity ends in `(<TEAMID>)`.

  **Clean tree.** It signs only from a git checkout of this repository whose
  `hack/release` and `hack/release-index-cms` are clean: when `git status
  --porcelain -- hack/release hack/release-index-cms` prints anything
  (a change or an untracked file) it refuses (`dirty-tree`), and outside a
  checkout it refuses (`not-a-checkout`). Commit or remove the change first.

  **Confirmation.** It reads `--in` once, into a private work directory, and
  from then on uses only that copy, which must be 1 to 64 KiB. It copies
  `sign-index.swift` and `der.swift` there too and compiles the copies (the
  tools mode 0500). Before the key is used it prints the sha256 of the copy of
  `--in`, of `sign-index.sh`, `sign-index.swift` and `der.swift`, the
  checkout's HEAD commit and the identity, then reads one line from
  `/dev/tty`: only exactly `y` goes on; anything else, or no answer, is a
  refusal (`not-confirmed`) and nothing is signed. Compare the input digest
  with `shasum -a 256` of the document `k3sm-write-index` wrote and the HEAD
  commit with the one you meant to release from.

  `sign-index.swift sign` takes the one keychain identity whose certificate
  common name is the `--identity` string (none or several is a refusal), then
  requires that certificate to be within its validity period, to carry the
  Developer ID Application marker extension `1.2.840.113635.100.6.1.13` and
  to have the subject OU `--team-id`; a failure names the check and prints no
  certificate data but the common name. It writes CMS SignedData with
  `CMSEncoder`: one signer, the
  content attached, SHA-256, and the chain with its root
  (`kCMSCertificateChainWithRootOrFail`), so the message carries the leaf,
  the Developer ID intermediate and the Apple root that `ReleaseIndexVerifier`
  requires as a chain of exactly three (the verifier trusts the root from the
  system anchor store, not from the message). The signature value is then
  timestamped through `http://timestamp.apple.com/ts01` (RFC 3161; the
  request carries only a SHA-256 hash, the service offers no https; 10 s
  connect and 30 s total timeouts, one retry): the reply's status must be
  granted and the token's message imprint must equal the hash sent before
  `der.swift add-token` adds the token to the signer as its unsigned
  `id-aa-timeStampToken` attribute. Before writing it checks the result: at
  most 262144 bytes, SHA-256 the only digest algorithm, attached `id-data`
  content, three certificates, exactly one signer with exactly one timestamp
  token, and `security cms -D` extracting content byte-identical to `--in`.
  The file is written to a temporary name in the `--out` directory with mode
  0644 and then linked to the `--out` name, which never replaces an existing
  file. Any failure, and an interrupt (INT, TERM, HUP), leaves no `--out`
  file, temporary or work directory. The compile and `curl` steps run under
  `env -i` with only `PATH`, `HOME`, `TMPDIR` (the work directory) and
  `DEVELOPER_DIR` when set, and `curl -q` reads no `.curlrc`; the keychain
  signer keeps the person's environment and login session, which it needs to
  reach the login keychain and its prompt. Its last line says the file is
  signed but **not yet verified**: it does not run the trust verification;
  `release.sh` step 9 does, with `k3sm-verify-index`. It never exports, prints
  or copies key material and never reads a password; the system asks the
  person at the Mac to allow the key's use.

  The attended run, by hand:

  ```
  hack/release/sign-index.sh --in <dir>/k3sm_<version>_release-index.json \
    --out <dir>/k3sm_<version>_release-index.p7m \
    --identity "Developer ID Application: <name> (<TEAMID>)" --team-id <TEAMID>
  ```

  - When the keychain asks whether to allow the key's use, answer **Allow**,
    never **Always Allow**, so every later use asks again.
  - The first proof of a new signer uses a throwaway document (any small JSON
    file) and a scratch `--out` directory (`mkdir -m 700`), then checks the
    result with `k3sm-verify-index`; delete the document, the scratch
    directory and the result afterwards. It is never a release's index.
- `sign-index.sh --self-test` replaces the keychain signer with a throwaway
  `openssl cms` chain (streamed, so the definite-length rewrite is exercised)
  and `curl` with a local `openssl ts -reply` authority (an executable, run
  scrubbed as the real one is), holds copies of the three files in a throwaway
  git checkout and answers the confirmation from a file in place of
  `/dev/tty`. It checks the happy path and every refusal: the attended checks,
  each argument check, a stale temporary, a dirty or missing checkout and each
  answer other than `y` (all before any signer call), the printed digests
  against the files' real hashes, that the signer gets the work-directory
  copy and that an `--in` changed after the copy changes nothing, `curl`'s
  `-q`, `--proto =http`, `--max-redirs 0` and `--max-filesize` and its scrubbed
  environment, a signer failure, a failed request (retried once), a rejected
  reply, a token over a different hash, and a SHA-1, two-signer or
  wrong-content result. It drives `sign-index.swift check-cert` with
  throwaway certificates: a Developer-ID-shaped leaf passes; an expired, a
  not-yet-valid, a markerless and a wrong-OU certificate each fail naming the
  check. It needs no keychain, network or terminal. `hack/ci.sh` runs it.
- `make-dmg.sh <k3sm.app> <out.dmg>` builds the image from an unsigned or
  ad-hoc signed app too, for local testing.
- `release.sh --self-test` runs every step above with fakes for `codesign`,
  `notarytool`, `stapler`, `spctl`, `hdiutil`, `gh`, `swift`,
  `k3sm-write-index`, `k3sm-verify-index`, `sign-index.sh`,
  `verify-release.sh` and the k3sm scripts.

## Credentials

- The Developer ID Application identity is non-exportable and set to prompt
  on use, in a keychain an automated session does not unlock. `release.sh`
  takes its name as an argument and never reads it.
- The notary credential is an App Store Connect API key stored under the
  keychain profile `k3sm-notary`. Scripts name the profile; they never read
  the key.
- `release.sh` (outside `--rehearsal`, `--plan` and `--self-test`),
  `sign-and-notarize.sh` and `sign-index.sh` (outside `--self-test`) and
  `publish.sh` refuse to
  run when `CLAUDECODE` or `K3SM_AUTO` is set, or without a terminal. Do not
  work around the refusal.
