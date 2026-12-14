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

// k3sm-verify-index <file.p7m> --team-id <ID> --kind stable|candidate [--tag <tag>]
//
// The release step's check of a signed release index with the verifier the
// app ships (VerifyIndexTool). It prints one line per decoded field and exits
// 0, or prints `REFUSE: <step>: <reason>` on standard error and exits 1; a
// usage error exits 2. Not part of the app bundle.

let outcome = VerifyIndexTool.run(Array(CommandLine.arguments.dropFirst()))
for line in outcome.stdout {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}
for line in outcome.stderr {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}
exit(outcome.exit.rawValue)
