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

// k3sm-verify-index --team-id <ID> --kind stable|candidate [--tag <tag>]
//                   [--expect-tag <tag>] [--] <file.p7m>
//
// The release step's check of a signed release index with the verifier the
// app ships (VerifyIndexTool). It prints one line per decoded field, then
// `p7m.sha256: <hex>` of the bytes it verified, and exits 0, or prints
// `REFUSE: <step>: <reason>` on standard error and exits 1; a usage error
// exits 2. The caller passes the Team ID it stamps into the app, compares the
// printed tag, issuedAt and p7m.sha256 with the release it is publishing, and
// never pipes the tool without pipefail. Not part of the app bundle. Only the
// shipped verifier is reachable from here: no word selects other roots.

let outcome = VerifyIndexTool.run(Array(CommandLine.arguments.dropFirst()))
for line in outcome.stdout {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}
for line in outcome.stderr {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}
exit(outcome.exit.rawValue)
