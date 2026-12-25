#!/usr/bin/env bash
# Copyright The k3sm Authors.
# SPDX-License-Identifier: Apache-2.0
#
# ci.sh -- the k3sm app repo's gate. Run from anywhere; it works on a lone clone.
#
#   0. the package declares no dependencies
#   1. swift build
#   2. swift test, once, with its swift-testing event stream: a failure names
#      the failing tests from the stream, and a stream this repo's reader does
#      not recognise is a failure; the acceptance gates of stage 12 read this
#      same stream (K3SM_APP_TEST_EVENTS) instead of running the suite again.
#      First hack/testresults.sh --self-test (the quarantine checker's table
#      tests); then the stream passes through that checker, which validates
#      hack/quarantine.txt and applies it for the tier (below), and swift
#      test's exit and the checker's are checked against each other
#   3. hack/build-app.sh into a temp dir (builds, signs and verifies the bundle;
#      the app icon is in it and reads back with a 1024-pixel member; the
#      MCP server is in it, sealed by the bundle's signature, and answers
#      initialize and tools/list over stdio with only its read-only tools;
#      the swap helper is at Contents/Helpers/k3sm-app-update, verifies, and
#      carries the identifier io.k3sm.app.update;
#      the development build's versions: 0.0.0 in both bundle keys and the
#      checkout's pseudo-version in K3smBuildVersion and k3sm-mcp's reply),
#      then hack/build-version.sh over fixture repositories
#   4. shellcheck over every hack/**/*.sh
#   5. hack/build-app.sh --payload with a fake payload: the refusals, the
#      manifest, the version stamp (and no K3smBuildVersion); then
#      make-dmg.sh on the result
#   6. sign-and-notarize.sh refuses to run unattended; sign-and-notarize.sh
#      --self-test (every Mach-O in a fixture bundle is found, ad-hoc signed and
#      verified by name, and an unsigned extra executable fails closed);
#      release.sh --self-test
#      (the release driver's refusals, checks and rehearsal, all with fakes);
#      verify-release.sh --self-test around the rehearsal app of step 5 (real
#      disk images, mounted read-only: a good one passes, each broken one fails);
#      measure-polls.sh --self-test (the poll-cost summary and its refusals)
#   7. every .swift file carries the Apache-2.0 header
#   8. no file exists under .github/workflows/ (no CI on GitHub)
#   9. the vendored status, alerts and datavol fixtures match a sibling k3sm
#      checkout, when one exists; each vendored release index corpus (stable
#      and candidate) matches k3sm's in both directions (the same file set, each file byte for
#      byte), and a K3SM_DIR that lacks it fails
#  10. the dependency supply-chain check: its self-test, then the live tree
#  11. every control carries a catalog help tag: the check's self-test, then
#      the live tree (hack/verify-help.sh, hack/help.allow)
#  12. the acceptance gates: hack/run-acceptance.sh --self-test (a planted
#      failing gate must red the runner), hack/acceptance/lib/test-passed.sh
#      --self-test (the gates' reader of swift-testing's event stream, over a
#      recorded stream), then every hack/acceptance/<name>.sh over the one
#      stream of stage 2 (--acceptance runs the suite once for them);
#      a gate that cannot run here says LAB-PENDING and exits 3, and is named
#      in the summary, never counted as a pass
#  13. the swap engine: swift build --product k3sm-app-update, every named
#      swap engine test listed by swift test list (a deleted test reds the
#      stage), and hack/verify-no-inplace-write.sh (its self-test, then the
#      live tree: the swap code never writes into a file in place). The full
#      run's stage 2 already ran the K3smSwapTests suite.
#  14. the shipped swap helper: hack/verify-shipped-helper.sh --self-test
#      (stand-ins that accept, refuse without a reason or for another reason,
#      change their fixture tree or the support directory, or are signed
#      without the hardened runtime or with an entitlement must red the
#      check; a changed release signing line must too), then the helper
#      built as a release builds it (the compiled Team ID pin and
#      requirements, no test seam), signed ad-hoc with the release flags: no
#      entitlements and the hardened runtime, on the helper and inside the
#      re-sealed bundle, and in every mode, confined by sandbox-exec where it
#      can nest, it refuses to act outside its private copy. Its requirement
#      check and bundle verifier are exercised only at attended signing.
#
#   hack/ci.sh [--acceptance | --swap-engine | --shipped-helper] [--tier fast|full] [--edited <file>]
#              [--packages <file> [--base <sha>]] [--dry-run]
#
# --tier picks how the suite's stream applies hack/quarantine.txt: full (the
# default) reds on every failing test; fast excuses a listed flake outside the
# targets the change edits, when every failing iteration carries its recorded
# signature. --edited names a file with one edited target per line (a target
# covers its <target>Tests too).
#
# hack/ci.sh --acceptance runs only stage 12. hack/ci.sh --swap-engine runs
# stage 13 with the K3smSwapTests suite itself (swift test --filter).
# hack/ci.sh --shipped-helper runs only stage 14. The gates cross-check the k3sm
# CLI source, so stage 12 needs a k3sm checkout (K3SM_DIR, or a sibling
# ../k3sm): the full run skips it by name on a lone clone, and --acceptance
# fails there.
#
# With no mode flag the gate is the full gate, unchanged. --packages <file> reads a
# k3sm-affected/v1 list (the format the affected-set selector writes; the reader is
# hack/lib/affected-mode.sh, with gate_lang=swift). No list line names a Swift
# target, so a list never narrows the suite: a missing, unreadable, malformed or
# unknown-version file, an @full line for app, an unresolved --base (default: the
# merge base with origin/main) or any non-doc change against it runs the full gate.
# Only when the diff holds doc files alone (*.md, docs/, LICENSE, NOTICE, DCO) is
# stage 2's swift test skipped; every other stage runs, and stage 12 then runs the
# suite once itself for its gates, as --acceptance does. --dry-run resolves the
# mode, prints the plan and exits before any stage runs. The mode flags go with the
# full run only, not with --acceptance, --swap-engine or --shipped-helper.
#
# K3SM_SWIFTPM_DISABLE_SANDBOX=1 passes --disable-sandbox to every swift
# package, build and test run. SwiftPM applies its own sandbox when it compiles
# the manifest and builds, and a process already inside a sandbox cannot apply
# another one (sandbox_apply: Operation not permitted). A sandboxed caller sets
# this to turn off the inner sandbox and keep its own. Unset, nothing changes.
set -euo pipefail
cd "$(dirname "$0")/.."

usage() { echo "usage: hack/ci.sh [--acceptance | --swap-engine | --shipped-helper] [--tier fast|full] [--edited <file>] [--packages <file> [--base <sha>]] [--dry-run]" >&2; exit 2; }
run_mode=all
test_tier=full
edited_file=""
pkg_file="" pkg_file_set=0 diff_base="" dry_run=0
while [ "$#" -gt 0 ]; do
	case "$1" in
	--acceptance | --swap-engine | --shipped-helper)
		[ "$run_mode" = all ] || usage
		run_mode="${1#--}"
		shift
		;;
	--tier) [ "$#" -ge 2 ] || usage; test_tier="$2"; shift 2 ;;
	--edited) [ "$#" -ge 2 ] || usage; edited_file="$2"; shift 2 ;;
	--packages) [ "$#" -ge 2 ] || usage; pkg_file="$2"; pkg_file_set=1; shift 2 ;;
	--base) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; diff_base="$2"; shift 2 ;;
	--dry-run) dry_run=1; shift ;;
	*) usage ;;
	esac
done
case "$test_tier" in fast | full) ;; *) echo "hack/ci.sh: --tier must be fast or full" >&2; exit 2 ;; esac
if [ -n "$diff_base" ] && [ "$pkg_file_set" = 0 ]; then
	echo "hack/ci.sh: --base goes with --packages" >&2; exit 2
fi
if [ "$run_mode" != all ] && { [ "$pkg_file_set" = 1 ] || [ "$dry_run" = 1 ]; }; then
	echo "hack/ci.sh: --packages and --dry-run go with the full run only" >&2; exit 2
fi
edited_args=()
if [ -n "$edited_file" ]; then
	[ -r "$edited_file" ] || { echo "hack/ci.sh: --edited $edited_file is not readable" >&2; exit 2; }
	while IFS= read -r t || [ -n "$t" ]; do
		case "$t" in '' | '#'*) continue ;; esac
		edited_args+=(--edited "$t")
	done < "$edited_file"
fi

# The --packages mode lives in hack/lib/affected-mode.sh, which defines read_packages
# and resolve_gate_mode and carries the k3sm-affected/v1 grammar; these are the
# variables that make it this repository's. A Swift gate has no module to narrow to:
# test_set is ./... (the whole swift test) or empty (doc-only change: skipped).
# ci_tmp is needed only while the mode resolves, so it is removed right after.
ci_tmp="$(mktemp -d "${TMPDIR:-/tmp}/app-ci-mode.XXXXXX")"
# Record this run in the gitignored .ci/last.json, best effort,
# never changing the exit status. A stage is the text of the last `echo "==> ..."` printed;
# on a red run that stage is the one that failed. ci_cleanup is the cleanup the EXIT
# handler runs first; a stage that owns a temp dir sets it instead of calling trap.
ci_root=$PWD
ci_cleanup=""
ci_last_stage=""
ci_note_stage() {
	case ${1:-} in
	"==> "*)
		ci_last_stage=${1#"==> "}
		ci_last_stage=${ci_last_stage#\[*\] } ;;
	esac
}
# echo is wrapped (not a DEBUG trap) so PIPESTATUS survives for the stages that read it.
echo() { ci_note_stage "${1:-}"; builtin echo "$@"; }
ci_json_str() {
	local s
	s=$(printf '%s' "$1" | tr -d '[:cntrl:]')
	s=${s//\\/\\\\}
	printf '%s' "${s//\"/\\\"}"
}
ci_record_last() {
	local rc=$1 result=green failed="" sha at tmpf
	# Record only where .ci/ is gitignored: a fixture tree that runs this script must stay clean.
	git -C "$ci_root" check-ignore -q .ci/last.json 2>/dev/null || return 0
	if [ "$rc" != 0 ]; then
		result=red
		[ -z "$ci_last_stage" ] || failed="\"$(ci_json_str "$ci_last_stage")\""
	elif [ "${dry_run:-0}" = 1 ]; then
		result=skipped
	fi
	sha=$(git -C "$ci_root" rev-parse HEAD 2>/dev/null) || sha=""
	at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	mkdir -p "$ci_root/.ci" && tmpf=$(mktemp "$ci_root/.ci/last.XXXXXX") || return 0
	printf '{"repo":"%s","sha":"%s","result":"%s","at":"%s","failed":[%s]}\n' \
		"$(ci_json_str "$(basename "$ci_root")")" "$sha" "$result" "$at" "$failed" >"$tmpf"
	mv -f "$tmpf" "$ci_root/.ci/last.json" || rm -f "$tmpf"
}
ci_done=0
ci_on_exit() {
	local rc=$1
	if [ "$rc" = 0 ] && [ "$ci_done" != 1 ]; then
		rc=1
		echo "ci: stopped before the end of the script with status 0 (a set -u abort under bash 3.2?); treating it as red" >&2
		[ -n "$ci_last_stage" ] || ci_last_stage=unknown
	fi
	if [ -n "$ci_cleanup" ]; then eval "$ci_cleanup" || true; fi
	ci_record_last "$rc" || true
	exit "$rc"
}
trap 'ci_on_exit $?' EXIT
# shellcheck disable=SC2016 # the EXIT handler evals this string
ci_cleanup='rm -rf "$ci_tmp"'
gate_repo=app
gate_lang=swift
# shellcheck source=hack/lib/affected-mode.sh
. hack/lib/affected-mode.sh
resolve_gate_mode
rm -rf "$ci_tmp"
ci_cleanup=""

# The Command Line Tools ship the swift-testing macro plugin in a directory
# SwiftPM does not search on its own; point the compiler at it. A full Xcode
# toolchain finds it without help, so this applies only when the plugin exists.
SWIFT_FLAGS=()
if [ "${K3SM_SWIFTPM_DISABLE_SANDBOX:-}" = 1 ]; then
	SWIFT_FLAGS=(--disable-sandbox)
fi
TEST_FLAGS=()
devdir="$(xcode-select -p 2>/dev/null || true)"
plugdir="$devdir/usr/lib/swift/host/plugins/testing"
if [ -n "$devdir" ] && [ -f "$plugdir/libTestingMacros.dylib" ]; then
	TEST_FLAGS=(-Xswiftc -plugin-path -Xswiftc "$plugdir")
fi

# shellcheck source=hack/acceptance/lib/test-passed.sh
. hack/acceptance/lib/test-passed.sh

# run_suite <dir>: the one swift test run of the whole package, its event
# stream at <dir>/events.jsonl. On a failure the failing tests are named from
# the stream before the run fails; a stream that cannot be read fails too. The
# CLI cross-check tests read K3SM_DIR, given here as the absolute path the
# acceptance gates also use, so the stream answers for the same checkout.
#
# The stream then passes through hack/testresults/main.swift (built here, its
# table tests run first), which validates hack/quarantine.txt and applies it
# for --tier. Its exit says whether swift test should have failed (0: no
# failure, 3: only registry-excused failures, 1: red), so the two exits are
# checked against each other and neither can turn the other green.
run_suite() {
	local dir="$1" status=0 k3sm_dir="${K3SM_DIR:-../k3sm}" env_args=() tr_rc=0
	echo "==> hack/testresults.sh --self-test (the quarantine checker)"
	bash hack/testresults.sh build "$dir/testresults"
	bash hack/testresults.sh --self-test "$dir/testresults"
	# Without a checkout K3SM_DIR stays as the caller left it, so the tests
	# that need one skip as they always have; ci.sh's own K3SM_DIR is never
	# changed, since later stages read whether the caller set it.
	# A K3SM_DIR the caller set must name a readable checkout: the drift
	# canary fails on it rather than skipping, and the run refuses it here.
	if [ -n "${K3SM_DIR:-}" ] && [ ! -r "$K3SM_DIR/pkg/install/fromstaging.go" ]; then
		echo "FAIL: K3SM_DIR=$K3SM_DIR has no readable pkg/install/fromstaging.go"
		exit 1
	fi
	if [ -d "$k3sm_dir/cmd/k3sm" ]; then
		env_args=("K3SM_DIR=$(cd "$k3sm_dir" && pwd)")
	fi
	# The console output still reaches the caller; test.log keeps a copy for
	# the failure lines. PIPESTATUS[0] is swift's exit, not tee's.
	env ${env_args[@]+"${env_args[@]}"} swift test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} ${TEST_FLAGS[@]+"${TEST_FLAGS[@]}"} \
		--experimental-event-stream-output "$dir/events.jsonl" 2>&1 | tee "$dir/test.log" || status=${PIPESTATUS[0]}
	echo "==> the quarantine registry (tier: $test_tier)"
	"$dir/testresults" --registry hack/quarantine.txt --tier "$test_tier" --events "$dir/events.jsonl" \
		--log "$dir/test.log" ${edited_args[@]+"${edited_args[@]}"} || tr_rc=$?
	case "$status:$tr_rc" in
	0:0) ;;
	1:3) echo "==> swift test failed only on quarantined tests (see QUARANTINED above)" ;;
	*:1)
		if [ "$status" != 0 ]; then
			echo "==> the failing tests"
			failure_names "$dir/events.jsonl" "$dir/test.log" "$dir/results.tsv"
		fi
		echo "FAIL: the test stage is RED (swift test exited $status); the RED lines above say why"
		exit 1
		;;
	*:0)
		echo "==> the failing tests"
		failure_names "$dir/events.jsonl" "$dir/test.log" "$dir/results.tsv"
		echo "FAIL: swift test exited $status and its stream holds no failure; read the log above"
		exit 1
		;;
	*)
		echo "FAIL: swift test exit $status and the quarantine checker's exit $tr_rc disagree"
		exit 1
		;;
	esac
	test_results "$dir/events.jsonl" > "$dir/results.tsv" || exit 1
	failed_tests "$dir/results.tsv"
}

# The acceptance stage (12). K3SM_DIR is resolved to an absolute path here
# because every gate changes to the repository root before reading it. The
# gates read the suite's event stream from <events> (stage 2's); with none,
# the stage runs the suite once itself.
acceptance_stage() {
	local k3sm_dir="${K3SM_DIR:-../k3sm}" events="${1:-}" suite_dir
	echo "==> acceptance gates (hack/run-acceptance.sh)"
	bash hack/run-acceptance.sh --self-test
	echo "==> hack/acceptance/lib/test-passed.sh --self-test"
	bash hack/acceptance/lib/test-passed.sh --self-test
	if [ ! -d "$k3sm_dir/cmd/k3sm" ]; then
		if [ "$run_mode" = acceptance ]; then
			echo "FAIL: no k3sm checkout at $k3sm_dir; the acceptance gates need one (set K3SM_DIR)"
			exit 1
		fi
		echo "    skipped: no k3sm checkout at $k3sm_dir (set K3SM_DIR); the gates cross-check its CLI source"
		return 0
	fi
	if [ -z "$events" ]; then
		echo "==> swift test (once, for every gate)"
		suite_dir="$(mktemp -d "${TMPDIR:-/tmp}/app-suite.XXXXXX")"
		# shellcheck disable=SC2016 # the path is fixed now, on purpose
		# The full run's $tmp (set when stage 2 was skipped) keeps its cleanup.
		ci_cleanup="rm -rf '$suite_dir'${tmp:+ '$tmp'}"
		run_suite "$suite_dir"
		events="$suite_dir/events.jsonl"
	fi
	K3SM_DIR="$(cd "$k3sm_dir" && pwd)" K3SM_APP_TEST_EVENTS="$events" bash hack/run-acceptance.sh
}
# The swap engine stage (13). The named tests are the gate's contract: each
# must be listed, so deleting or renaming one reds the stage. With "run" the
# suite itself runs here; the full run already ran it in stage 2.
SWAP_TESTS=(swapSuccessKeepsPreviousCopy missingHandshakeRollsBack earlyExitRollsBack
	parentNeverExitsAbandonsKeepsStaged killAtEveryJournalStepReconciles requestNamingAnotherDirectoryRefused
	oldExecutableInodeUnchanged renameErrnoOutcomes exdevCopiesOntoTargetVolume exitWatcherTreatsESRCHAsExited
	startTimeMismatchCountsAsExited floorReadFromInstalledBundle handshakeBoundToLaunchedCdhash
	helperCopyMustMatchBundledHelper previousCopyVerifiesUnderNonBundleName reconcileDecisionTable
	goBackRestoresOnlyTheRecordedCopy rollbackRestoresThePriorRecord journalNamesOutsideGrammarAreNeverUsed
	stagedTreeMustBePrivate volumeRefusedBeforeTheAppQuits reconcileSurvivesDevRenumbering
	floorOnlyRises goBackBelowTheFloorIsRefused aFloorLoweredAfterTheFactIsRefused crashBeforeTheSwapClearsTheStaleRecord)
swap_engine_stage() {
	echo "==> swap engine (k3sm-app-update, K3smSwapTests, the in-place write guard)"
	swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --product k3sm-app-update
	if [ "${1:-}" = run ]; then
		swift test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} ${TEST_FLAGS[@]+"${TEST_FLAGS[@]}"} --filter K3smSwapTests
	fi
	local listed missing=0 name
	listed="$(swift test list ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} ${TEST_FLAGS[@]+"${TEST_FLAGS[@]}"} 2>/dev/null)"
	# Red-path check, so the match below cannot pass vacuously.
	! grep -Eq '^K3smSwapTests\.[A-Za-z]+/noSuchSwapTest\(' <<<"$listed" \
		|| { echo "FAIL: the named-test match accepts a test that does not exist"; exit 1; }
	for name in "${SWAP_TESTS[@]}"; do
		# A here-string, not a pipe: grep -q exits at its first match, and a
		# printf still writing would die of SIGPIPE and fail the pipeline.
		grep -Eq "^K3smSwapTests\.[A-Za-z]+/${name}\(" <<<"$listed" \
			|| { echo "    missing named test: $name"; missing=1; }
	done
	[ "$missing" = 0 ] || { echo "FAIL: the swap engine gate's named tests must exist in K3smSwapTests"; exit 1; }
	echo "    ok (${#SWAP_TESTS[@]} named tests listed)"
	bash hack/verify-no-inplace-write.sh --self-test
	bash hack/verify-no-inplace-write.sh
}

# The shipped helper stage (14): the self-test proves each check can fail,
# then the release-built helper is checked.
shipped_helper_stage() {
	echo "==> the shipped swap helper (hack/verify-shipped-helper.sh)"
	bash hack/verify-shipped-helper.sh --self-test
	bash hack/verify-shipped-helper.sh
}

if [ "$run_mode" = acceptance ]; then
	acceptance_stage
	echo "app ci --acceptance: green"
	ci_done=1
	exit 0
fi
if [ "$run_mode" = swap-engine ]; then
	swap_engine_stage run
	echo "app ci --swap-engine: green"
	ci_done=1
	exit 0
fi
if [ "$run_mode" = shipped-helper ]; then
	shipped_helper_stage
	echo "app ci --shipped-helper: green"
	ci_done=1
	exit 0
fi

echo "==> no third-party dependencies"
# The package depends on nothing outside the toolchain, which is also why there
# is no Package.resolved to commit: SwiftPM writes one only when it has pins.
deps="$(swift package ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} show-dependencies 2>&1)"
# A here-string, not a pipe: grep -q exits at its first match, and a printf
# still writing would die of SIGPIPE and fail the check under pipefail.
grep -q '^No external dependencies found' <<<"$deps" \
	|| { echo "FAIL: the package must not declare dependencies:"; printf '%s\n' "$deps"; exit 1; }
[ ! -e Package.resolved ] || grep -q '"pins" : \[\s*\]' Package.resolved \
	|| { echo "FAIL: Package.resolved carries pins"; exit 1; }
echo "    ok"

echo "==> swift build"
# ${arr[@]+"${arr[@]}"} expands to nothing for an empty array; macOS bash 3.2
# treats a bare "${arr[@]}" on an empty array as unbound under set -u.
swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}

# Not a bare mktemp -d: on macOS that ignores TMPDIR and uses the system temp
# folder, so a gate's own TMPDIR would never see this tree.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/app-ci.XXXXXX")"
# shellcheck disable=SC2016 # the EXIT handler evals this string
ci_cleanup='rm -rf "$tmp"'
mkdir "$tmp/suite"

echo "==> swift test"
if [ ${#test_set[@]} -gt 0 ]; then
	run_suite "$tmp/suite"
else
	echo "    skipped (no affected target)"
fi

echo "==> hack/build-app.sh (temp dir)"
bash hack/build-app.sh "$tmp/out"
[ -d "$tmp/out/k3sm.app" ] || { echo "FAIL: bundle not produced"; exit 1; }
[ ! -e "$tmp/out/k3sm.app/Contents/Resources/payload" ] || { echo "FAIL: a payload appeared without --payload"; exit 1; }
cmp -s hack/demo/release-tour.json "$tmp/out/k3sm.app/Contents/Resources/demo/release-tour.json" \
	|| { echo "FAIL: the bundle's Resources/demo/release-tour.json is missing or differs from hack/demo"; exit 1; }
# The icon is in the bundle, named by Info.plist, and readable back into an
# iconset whose largest member is the 1024-pixel render.
icns="$tmp/out/k3sm.app/Contents/Resources/AppIcon.icns"
[ -f "$icns" ] || { echo "FAIL: the bundle has no Contents/Resources/AppIcon.icns"; exit 1; }
[ "$(plutil -extract CFBundleIconFile raw "$tmp/out/k3sm.app/Contents/Info.plist")" = AppIcon ] \
	|| { echo "FAIL: Info.plist CFBundleIconFile is not AppIcon"; exit 1; }
iconutil -c iconset "$icns" -o "$tmp/AppIcon.iconset" \
	|| { echo "FAIL: iconutil cannot read the bundle's AppIcon.icns"; exit 1; }
big="$tmp/AppIcon.iconset/icon_512x512@2x.png"
[ -f "$big" ] || { echo "FAIL: AppIcon.icns has no 512x512@2x member"; exit 1; }
[ "$(sips -g pixelWidth "$big" | awk '/pixelWidth/ {print $2}')" = 1024 ] \
	&& [ "$(sips -g pixelHeight "$big" | awk '/pixelHeight/ {print $2}')" = 1024 ] \
	|| { echo "FAIL: the 512x512@2x icon is not 1024x1024"; exit 1; }
echo "    ok (app icon)"
# The accent colour Info.plist names (NSAccentColorName) is a colour the
# bundled Assets.car holds, so the bundle never names a set it lacks, and the
# bundled catalog is the committed one AccentCatalogTests checked. assetutil
# ships with macOS; without it the gate fails, never skips.
[ -x /usr/bin/assetutil ] || { echo "FAIL: /usr/bin/assetutil is missing; the accent catalog cannot be checked"; exit 1; }
car="$tmp/out/k3sm.app/Contents/Resources/Assets.car"
[ -f "$car" ] || { echo "FAIL: the bundle has no Contents/Resources/Assets.car"; exit 1; }
cmp -s Resources/Assets.car "$car" \
	|| { echo "FAIL: the bundle's Contents/Resources/Assets.car differs from the committed Resources/Assets.car"; exit 1; }
accent="$(plutil -extract NSAccentColorName raw "$tmp/out/k3sm.app/Contents/Info.plist")" \
	|| { echo "FAIL: Info.plist has no NSAccentColorName"; exit 1; }
/usr/bin/assetutil --info "$car" > "$tmp/assets.json" \
	|| { echo "FAIL: assetutil cannot read the bundle's Assets.car"; exit 1; }
found=
i=1
while name="$(plutil -extract "$i.Name" raw "$tmp/assets.json" 2>/dev/null)"; do
	if [ "$name" = "$accent" ] && [ "$(plutil -extract "$i.AssetType" raw "$tmp/assets.json" 2>/dev/null)" = Color ]; then
		found=1
	fi
	i=$((i + 1))
done
[ -n "$found" ] || { echo "FAIL: Info.plist NSAccentColorName '$accent' names no colour in the bundle's Assets.car"; exit 1; }
echo "    ok (accent colour)"
# The read-only MCP server: in the bundle, signed and sealed with it, and
# answering on stdio. Only initialize and tools/list are sent, so nothing
# runs the CLI and no call is logged.
mcp="$tmp/out/k3sm.app/Contents/MacOS/k3sm-mcp"
[ -x "$mcp" ] || { echo "FAIL: the bundle has no Contents/MacOS/k3sm-mcp"; exit 1; }
codesign --verify --strict "$mcp" || { echo "FAIL: k3sm-mcp does not verify"; exit 1; }
codesign --verify --strict --deep "$tmp/out/k3sm.app" || { echo "FAIL: the bundle does not verify with k3sm-mcp in it"; exit 1; }
printf '%s\n' \
	'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"ci","version":"0"}}}' \
	'{"jsonrpc":"2.0","method":"notifications/initialized"}' \
	'{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
	| "$mcp" > "$tmp/mcp.out" 2> "$tmp/mcp.err" \
	|| { echo "FAIL: k3sm-mcp exited non-zero"; cat "$tmp/mcp.err"; exit 1; }
[ "$(wc -l < "$tmp/mcp.out" | tr -d ' ')" = 2 ] || { echo "FAIL: k3sm-mcp did not write exactly two replies"; cat "$tmp/mcp.out"; exit 1; }
grep -q '"protocolVersion":"2025-06-18"' "$tmp/mcp.out" || { echo "FAIL: k3sm-mcp did not negotiate 2025-06-18"; cat "$tmp/mcp.out"; exit 1; }
tools="$(grep -o '"name":"k3sm_[a-z_]*"' "$tmp/mcp.out" | sort -u | tr '\n' ' ')"
[ "$tools" = '"name":"k3sm_alerts" "name":"k3sm_events" "name":"k3sm_metrics" "name":"k3sm_nodes" "name":"k3sm_status" "name":"k3sm_update_status" ' ] \
	|| { echo "FAIL: k3sm-mcp lists other tools: $tools"; exit 1; }
! grep -q '"readOnlyHint":false' "$tmp/mcp.out" || { echo "FAIL: a k3sm-mcp tool is not read-only"; exit 1; }
echo "    ok (k3sm-mcp: signed, sealed, six read-only tools on stdio)"
# The swap helper: in Contents/Helpers, signed under its own identifier (the
# one its requirement names) and sealed by the bundle's signature.
helper="$tmp/out/k3sm.app/Contents/Helpers/k3sm-app-update"
[ -x "$helper" ] || { echo "FAIL: the bundle has no Contents/Helpers/k3sm-app-update"; exit 1; }
codesign --verify --strict -R='identifier "io.k3sm.app.update"' "$helper" \
	|| { echo "FAIL: k3sm-app-update does not verify as io.k3sm.app.update"; exit 1; }
# Captured first, then matched: piped into grep -q, codesign could still be
# writing after the match and die of SIGPIPE, failing the check under pipefail.
helper_info="$(codesign -dv "$helper" 2>&1)" \
	|| { echo "FAIL: codesign -dv could not read k3sm-app-update"; printf '%s\n' "$helper_info"; exit 1; }
grep -qx 'Identifier=io.k3sm.app.update' <<<"$helper_info" \
	|| { echo "FAIL: k3sm-app-update's identifier is not io.k3sm.app.update"; exit 1; }
echo "    ok (k3sm-app-update: in Contents/Helpers, signed as io.k3sm.app.update)"
# A development build: both bundle versions stay 0.0.0 (the app's
# developer-build rule reads that) and K3smBuildVersion carries the
# checkout's pseudo-version, which k3sm-mcp reports as its own.
dplist="$tmp/out/k3sm.app/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion; do
	[ "$(plutil -extract "$key" raw "$dplist")" = 0.0.0 ] \
		|| { echo "FAIL: a development build's $key is not 0.0.0"; exit 1; }
done
devver="$(plutil -extract K3smBuildVersion raw "$dplist" 2>/dev/null || true)"
grep -Eqx 'v[0-9]+\.[0-9]+\.[0-9]+-0\.[0-9]{14}-[0-9a-f]{12}(\+dirty)?' <<<"$devver" \
	|| { echo "FAIL: a development build's K3smBuildVersion is not a pseudo-version: '$devver'"; exit 1; }
[ "$devver" = "$(bash hack/build-version.sh)" ] \
	|| { echo "FAIL: K3smBuildVersion '$devver' is not this checkout's pseudo-version"; exit 1; }
grep -qF "\"version\":\"$devver\"" "$tmp/mcp.out" \
	|| { echo "FAIL: k3sm-mcp does not report $devver"; cat "$tmp/mcp.out"; exit 1; }
grep -qF "k3sm-mcp $devver:" "$tmp/mcp.err" || { echo "FAIL: k3sm-mcp's stderr line does not name $devver"; cat "$tmp/mcp.err"; exit 1; }
echo "    ok (development version $devver)"

echo "==> hack/build-version.sh (fixture repositories)"
# Each case is a throwaway repository with a fixed commit time, so the
# expected pseudo-version is exact: Go's form, the next patch after the
# highest reachable vX.Y.Z tag, pre-release tags ignored, +dirty for changes.
# The caller's K3SM_DIR is dropped so only a fixture k3sm sibling counts.
vgit() { git -C "$1" -c user.name=ci -c user.email=ci@invalid -c commit.gpgsign=false -c tag.gpgsign=false "${@:2}"; }
vrepo="$tmp/vrepo"
mkdir -p "$vrepo"
vgit "$vrepo" init -q
printf 'a\n' > "$vrepo/a"
vgit "$vrepo" add a
GIT_COMMITTER_DATE='2026-10-16T22:15:30Z' GIT_AUTHOR_DATE='2026-10-16T22:15:30Z' vgit "$vrepo" commit -q -m one
vsha="$(vgit "$vrepo" rev-parse HEAD | cut -c1-12)"
expect_version() {
	local name="$1" dir="$2" want="$3" got
	got="$(env -u K3SM_DIR bash hack/build-version.sh "$dir")"
	[ "$got" = "$want" ] || { echo "FAIL: build-version $name: got '$got', want '$want'"; exit 1; }
	echo "    $name: $got"
}
expect_version "no tag" "$vrepo" "v0.0.0-0.20261016221530-$vsha"
vgit "$vrepo" tag v0.1.7
vgit "$vrepo" tag v0.1.10
vgit "$vrepo" tag v0.2.0-rc.1
vgit "$vrepo" tag not-a-version
expect_version "highest release tag" "$vrepo" "v0.1.11-0.20261016221530-$vsha"
printf 'b\n' > "$vrepo/b"
expect_version "modified tree" "$vrepo" "v0.1.11-0.20261016221530-$vsha+dirty"
vk3sm="$tmp/k3sm"
mkdir -p "$vk3sm"
vgit "$vk3sm" init -q
printf 'k\n' > "$vk3sm/k"
vgit "$vk3sm" add k
vgit "$vk3sm" commit -q -m one
vgit "$vk3sm" tag v0.2.3
vgit "$vk3sm" tag v0.2.4-rc.1
expect_version "k3sm sibling's release tag" "$vrepo" "v0.2.4-0.20261016221530-$vsha+dirty"
mkdir -p "$vrepo/sub"
expect_version "inside another repository" "$vrepo/sub" "v0.0.0-unknown"
mkdir -p "$tmp/tarball"
expect_version "outside git" "$tmp/tarball" "v0.0.0-unknown"

echo "==> desktop rollout target selection"
bash hack/test-desktop-rollout.sh

echo "==> shellcheck (hack/**/*.sh)"
command -v shellcheck >/dev/null || { echo "FAIL: shellcheck is not on this host; it runs in a k3sm pod, never installed on the host (containers only, CONTRIBUTING.md)"; exit 1; }
find hack -name '*.sh' -print0 | xargs -0 shellcheck
echo "    ok"

echo "==> hack/build-app.sh --payload (fake payload)"
# A tiny stand-in for the stage.sh tree: an executable k3sm and one data file.
make_payload() {
	mkdir -p "$1/share"
	printf '#!/bin/sh\necho "k3sm v1.2.3"\n' > "$1/k3sm"
	printf 'fixture\n' > "$1/share/notes.txt"
	chmod 0755 "$1" "$1/share" "$1/k3sm"
	chmod 0644 "$1/share/notes.txt"
}
# Each refusal must fail before anything is built and leave no bundle.
expect_refused() {
	local name="$1"; shift
	local out="$tmp/refused-$name"
	if bash hack/build-app.sh "$@" "$out" > "$tmp/refused.log" 2>&1; then
		echo "FAIL: build-app accepted: $name"; cat "$tmp/refused.log"; exit 1
	fi
	grep -q 'refused' "$tmp/refused.log" || { echo "FAIL: no refusal message: $name"; cat "$tmp/refused.log"; exit 1; }
	[ ! -e "$out/k3sm.app" ] || { echo "FAIL: a bundle was produced: $name"; exit 1; }
	echo "    refused: $name"
}
# A sandboxed process cannot set the setuid bit: chmod succeeds and the bit is
# dropped, so the setuid fixture would not be setuid and its refusal check
# would fail for the wrong reason. Probe once and skip only that case.
payload_cases="symlink setuid group-writable other-writable-dir no-k3sm"
touch "$tmp/setuid-probe"
chmod 4755 "$tmp/setuid-probe"
if [ ! -u "$tmp/setuid-probe" ]; then
	echo "    setuid checks skipped: this sandbox strips the setuid bit"
	payload_cases="symlink group-writable other-writable-dir no-k3sm"
fi
rm -f "$tmp/setuid-probe"
for case in $payload_cases; do
	bad="$tmp/bad-$case"
	make_payload "$bad"
	case "$case" in
	symlink) ln -s /etc/hosts "$bad/share/hosts" ;;
	setuid) chmod 4755 "$bad/k3sm" ;;
	group-writable) chmod 0664 "$bad/share/notes.txt" ;;
	other-writable-dir) chmod 0757 "$bad/share" ;;
	no-k3sm) rm "$bad/k3sm" ;;
	esac
	expect_refused "$case" --payload "$bad"
done
expect_refused "version-not-xyz" --version 1.2
expect_refused "version-injection" --version '1.2.3;id'
expect_refused "rehearsal-with-team-id" --rehearsal --team-id ABCDE12345

fx="$tmp/payload"
make_payload "$fx"
bash hack/build-app.sh --version 1.2.3 --payload "$fx" "$tmp/payload-out" > "$tmp/payload-build.log" 2>&1 \
	|| { echo "FAIL: build-app --payload"; cat "$tmp/payload-build.log"; exit 1; }
papp="$tmp/payload-out/k3sm.app"
[ "$(plutil -extract CFBundleShortVersionString raw "$papp/Contents/Info.plist")" = 1.2.3 ] \
	|| { echo "FAIL: CFBundleShortVersionString is not 1.2.3"; exit 1; }
[ "$(plutil -extract CFBundleVersion raw "$papp/Contents/Info.plist")" = 1.2.3 ] \
	|| { echo "FAIL: CFBundleVersion is not 1.2.3"; exit 1; }
! plutil -extract K3smBuildVersion raw "$papp/Contents/Info.plist" > /dev/null 2>&1 \
	|| { echo "FAIL: a --version build carries K3smBuildVersion"; exit 1; }
diff -r "$fx" "$papp/Contents/Resources/payload" || { echo "FAIL: the payload copy differs from its source"; exit 1; }
want="$( (cd "$fx" && /usr/bin/shasum -a 256 k3sm share/notes.txt) )"
got="$(cat "$papp/Contents/Resources/payload.sha256")"
[ "$want" = "$got" ] || { echo "FAIL: payload manifest"; echo "want:"; echo "$want"; echo "got:"; echo "$got"; exit 1; }
codesign --verify --strict --deep "$papp" || { echo "FAIL: the payload bundle does not verify"; exit 1; }
echo "    ok (manifest, version stamp, signature)"
bash hack/build-app.sh --rehearsal --version 1.2.3 --payload "$fx" "$tmp/rehearsal-out" > "$tmp/rehearsal-build.log" 2>&1 \
	|| { echo "FAIL: build-app --rehearsal"; cat "$tmp/rehearsal-build.log"; exit 1; }
[ "$(plutil -extract CFBundleIdentifier raw "$tmp/rehearsal-out/k3sm.app/Contents/Info.plist")" = io.k3sm.app.rehearsal ] \
	|| { echo "FAIL: --rehearsal did not set the bundle id io.k3sm.app.rehearsal"; exit 1; }
[ "$(plutil -extract CFBundleIdentifier raw "$papp/Contents/Info.plist")" = io.k3sm.app ] \
	|| { echo "FAIL: a release build's bundle id is not io.k3sm.app"; exit 1; }
echo "    ok (--rehearsal bundle id)"

echo "==> hack/release/make-dmg.sh"
bash hack/release/make-dmg.sh "$papp" "$tmp/k3sm.dmg" > /dev/null
[ -s "$tmp/k3sm.dmg" ] || { echo "FAIL: no disk image"; exit 1; }
rm -f "$tmp/k3sm.dmg"
echo "    ok"

echo "==> hack/release/sign-and-notarize.sh refuses unattended runs"
# The app path does not exist, so even a broken refusal would stop at
# argument checking before any codesign call. Exit 3 is the refusal itself.
expect_sign_refusal() {
	local name="$1"; shift
	local status=0
	"$@" bash hack/release/sign-and-notarize.sh "$tmp/none.app" "$tmp/none.dmg" none ABCDE12345 \
		< /dev/null > "$tmp/sign.log" 2>&1 || status=$?
	[ "$status" = 3 ] || { echo "FAIL: $name: exit $status, want 3"; cat "$tmp/sign.log"; exit 1; }
	grep -q '^sign-and-notarize: refused' "$tmp/sign.log" || { echo "FAIL: $name: no refusal message"; exit 1; }
	! grep -q '^==> ' "$tmp/sign.log" || { echo "FAIL: $name: ran past the refusal"; exit 1; }
	echo "    refused: $name"
}
expect_sign_refusal "CLAUDECODE set" env CLAUDECODE=1
expect_sign_refusal "K3SM_AUTO set" env -u CLAUDECODE K3SM_AUTO=1
expect_sign_refusal "stdin not a terminal" env -u CLAUDECODE -u K3SM_AUTO

echo "==> hack/release/sign-and-notarize.sh --self-test"
bash hack/release/sign-and-notarize.sh --self-test > "$tmp/sign-selftest.log" 2>&1 \
	|| { echo "FAIL: sign-and-notarize.sh --self-test"; cat "$tmp/sign-selftest.log"; exit 1; }
tail -n 1 "$tmp/sign-selftest.log" | sed 's/^/    /'
echo "==> hack/release/sign-index.sh --self-test"; bash hack/release/sign-index.sh --self-test > "$tmp/sign-index-selftest.log" 2>&1 || { echo "FAIL: sign-index.sh --self-test"; cat "$tmp/sign-index-selftest.log"; exit 1; }

echo "==> hack/release/release.sh --self-test"
bash hack/release/release.sh --self-test > "$tmp/release-selftest.log" 2>&1 \
	|| { echo "FAIL: release.sh --self-test"; cat "$tmp/release-selftest.log"; exit 1; }
tail -n 1 "$tmp/release-selftest.log" | sed 's/^/    /'

echo "==> hack/release/verify-release.sh --self-test (the rehearsal app)"
bash hack/release/verify-release.sh --self-test "$tmp/rehearsal-out/k3sm.app" > "$tmp/verify-selftest.log" 2>&1 \
	|| { echo "FAIL: verify-release.sh --self-test"; cat "$tmp/verify-selftest.log"; exit 1; }
tail -n 1 "$tmp/verify-selftest.log" | sed 's/^/    /'

echo "==> hack/measure-polls.sh --self-test"
bash hack/measure-polls.sh --self-test > "$tmp/measure-selftest.log" 2>&1 \
	|| { echo "FAIL: measure-polls.sh --self-test"; cat "$tmp/measure-selftest.log"; exit 1; }
tail -n 1 "$tmp/measure-selftest.log" | sed 's/^/    /'

echo "==> license headers (.swift)"
header="hack/boilerplate/boilerplate.swift.txt"
n="$(wc -l < "$header" | tr -d ' ')"
missing=0
while IFS= read -r -d '' f; do
	start=1
	# Package.swift must keep the tools-version comment on line 1.
	first="$(head -n 1 "$f")"
	if grep -q '^// swift-tools-version' <<<"$first"; then start=2; fi
	# sed reads the whole file, so no stage of this pipe dies of SIGPIPE under
	# pipefail (tail | head did, for any file larger than the pipe buffer).
	if ! sed -n "${start},$((start + n - 1))p" "$f" | cmp -s - "$header"; then
		echo "    missing header: $f"; missing=1
	fi
done < <(find . -name '*.swift' -not -path './.build/*' -not -path './.git/*' -print0)
[ "$missing" = 0 ] || { echo "FAIL: add the header in $header to the files above"; exit 1; }
echo "    ok"

echo "==> no workflow files (.github/workflows)"
# There is no CI on GitHub: no file may exist under .github/workflows/, of any name,
# commented out or not. Dotfiles, nested files and symlinks count.
wf_present() { # <dir>: print each entry under it; exit 0 iff there is one
	[ -e "$1" ] || [ -L "$1" ] || return 1
	[ -d "$1" ] || { echo "$1"; return 0; }
	find "$1" -mindepth 1 \( -type f -o -type l \) | grep . 
}
if found="$(wf_present .github/workflows)"; then
	printf '%s\n' "$found" | sed 's/^/    PRESENT: /'
	echo "FAIL: no workflow file may exist (no CI on GitHub)"; exit 1
fi
# Red-path check, so the scan above cannot pass vacuously.
mkdir -p "$tmp/wf/.github/workflows" && printf '# off\n' > "$tmp/wf/.github/workflows/.c.yml"
wf_present "$tmp/wf/.github/workflows" >/dev/null || { echo "FAIL: the scan missed a commented-out dotfile workflow"; exit 1; }
mkdir -p "$tmp/wf2/.github" && : > "$tmp/wf2/.github/dependabot.yml"
! wf_present "$tmp/wf2/.github/workflows" >/dev/null || { echo "FAIL: the scan flagged a repo with no workflows dir"; exit 1; }
echo "    ok"

echo "==> status fixtures (vendored from k3sm)"
# k3sm owns the status JSON contract and its golden fixtures. The copies under
# Tests/K3smStatusTests/Fixtures must match byte for byte. K3SM_DIR names a k3sm
# checkout; a sibling ../k3sm is used when present. A lone clone skips this.
k3sm_dir="${K3SM_DIR:-../k3sm}"
golden="$k3sm_dir/pkg/status/testdata"
if [ -d "$golden" ]; then
	drift=0
	for f in Tests/K3smStatusTests/Fixtures/status_*.json; do
		if ! cmp -s "$f" "$golden/$(basename "$f")"; then
			echo "    DRIFT: $f differs from $golden/$(basename "$f")"; drift=1
		fi
	done
	# The MCP alerts tool's fixtures (k3sm alerts -o json), byte for byte
	# against k3sm's goldens of the same name.
	for f in Tests/K3smStatusTests/Fixtures/alerts_json_*.json; do
		if ! cmp -s "$f" "$golden/$(basename "$f")"; then
			echo "    DRIFT: $f differs from $golden/$(basename "$f")"; drift=1
		fi
	done
	[ "$drift" = 0 ] || { echo "FAIL: re-copy the fixtures from $golden"; exit 1; }
	echo "    ok (against $golden)"
	# The Storage tab's data volume fixtures (k3sm datavol status -o json),
	# byte for byte against k3sm's goldens of the same name.
	dv_golden="$k3sm_dir/cmd/k3sm/testdata"
	# The status stream's first frame (k3sm status --watch -o json) too.
	for f in Tests/K3smStatusTests/Fixtures/datavol_status_json_*.json Tests/K3smStatusTests/Fixtures/status_stream_*.golden; do
		if ! cmp -s "$f" "$dv_golden/$(basename "$f")"; then
			echo "    DRIFT: $f differs from $dv_golden/$(basename "$f")"; drift=1
		fi
	done
	[ "$drift" = 0 ] || { echo "FAIL: re-copy the datavol and stream fixtures from $dv_golden"; exit 1; }
	echo "    ok (against $dv_golden)"
else
	echo "    skipped: no k3sm checkout at $k3sm_dir (set K3SM_DIR)"
fi

echo "==> developer-mode marker path (shared with k3sm)"
# The app checks the developer-mode marker at the path k3sm writes it to.
# Both hardcode it; the quoted path on k3sm's constant line and the app's
# DeveloperMode.markerPath must be the same string. A k3sm checkout that
# predates the constant passes with a warning; a lone clone skips.
dm_go="$k3sm_dir/pkg/install/developermode.go"
dm_swift=Sources/K3smInstall/DeveloperMode.swift
dm_app="$(sed -n 's/^[[:space:]]*public static let markerPath = "\([^"]*\)"$/\1/p' "$dm_swift")"
[ -n "$dm_app" ] && [ "$(printf '%s\n' "$dm_app" | wc -l | tr -d ' ')" = 1 ] \
	|| { echo "FAIL: no single markerPath line in $dm_swift"; exit 1; }
if [ -f "$dm_go" ]; then
	dm_k3sm="$(sed -n 's/^[[:space:]]*\(const[[:space:]][[:space:]]*\)\{0,1\}DeveloperModeMarkerPath = "\([^"]*\)"$/\2/p' "$dm_go")"
	[ "$(printf '%s\n' "$dm_k3sm" | wc -l | tr -d ' ')" = 1 ] || dm_k3sm=""
	[ -n "$dm_k3sm" ] || { echo "FAIL: no DeveloperModeMarkerPath = \"...\" line in $dm_go"; exit 1; }
	[ "$dm_k3sm" = "$dm_app" ] \
		|| { echo "FAIL: marker path drift: k3sm $dm_k3sm, app $dm_app"; exit 1; }
	echo "    ok ($dm_app)"
elif [ -d "$k3sm_dir/pkg/install" ]; then
	echo "    WARN: $dm_go does not exist yet; the app's $dm_app is not compared"
else
	echo "    skipped: no k3sm checkout at $k3sm_dir (set K3SM_DIR)"
fi

echo "==> release index fixtures (vendored from k3sm)"
# k3sm owns the k3sm-release-index/v1 and k3sm-release-index-rc/v1 contracts,
# their golden documents and their refusal corpora. Each copy under
# Tests/K3smStatusTests/Fixtures must hold exactly k3sm's files, byte for byte:
# a file k3sm adds or drops is a failure here, not a test this side never runs.
# SHA256SUMS is this side's own manifest, checked by the Swift tests. A K3SM_DIR
# without a corpus fails; a lone clone with no k3sm skips.
ri_list() { (cd "$1" && for f in *; do [ "$f" = SHA256SUMS ] || printf '%s\n' "$f"; done) | LC_ALL=C sort; }
for ri_name in release-index release-index-rc; do
	ri_local="Tests/K3smStatusTests/Fixtures/$ri_name"
	ri_golden="$k3sm_dir/pkg/update/testdata/$ri_name"
	if [ -d "$ri_golden" ]; then
		[ -d "$ri_local" ] || { echo "FAIL: no $ri_local; copy the release index corpus from $ri_golden"; exit 1; }
		ri_want="$(ri_list "$ri_golden")"
		ri_have="$(ri_list "$ri_local")"
		if [ "$ri_want" != "$ri_have" ]; then
			echo "    DRIFT: the file sets differ (< k3sm, > app):"
			diff <(printf '%s\n' "$ri_want") <(printf '%s\n' "$ri_have") | grep '^[<>]' | sed 's/^/      /' || true
			echo "FAIL: re-copy the release index corpus from $ri_golden"; exit 1
		fi
		drift=0
		while IFS= read -r f; do
			if ! cmp -s "$ri_local/$f" "$ri_golden/$f"; then
				echo "    DRIFT: $ri_local/$f differs from $ri_golden/$f"; drift=1
			fi
		done <<<"$ri_want"
		[ "$drift" = 0 ] || { echo "FAIL: re-copy the release index corpus from $ri_golden"; exit 1; }
		echo "    ok ($(printf '%s\n' "$ri_want" | wc -l | tr -d ' ') files, against $ri_golden)"
	elif [ -n "${K3SM_DIR:-}" ]; then
		echo "FAIL: K3SM_DIR=$K3SM_DIR has no $ri_golden"; exit 1
	else
		echo "    skipped: no k3sm checkout at $k3sm_dir (set K3SM_DIR)"
	fi
done

echo "==> dependency supply-chain (hack/verify-deps.sh)"
bash hack/verify-deps.sh --self-test
bash hack/verify-deps.sh

echo "==> help tags (hack/verify-help.sh)"
bash hack/verify-help.sh --self-test
bash hack/verify-help.sh

# A skipped stage 2 left no stream, so stage 12 runs the suite once itself.
if [ ${#test_set[@]} -gt 0 ]; then
	acceptance_stage "$tmp/suite/events.jsonl"
else
	acceptance_stage
fi

swap_engine_stage

shipped_helper_stage

# DCO sign-off (there is no CI on GitHub: this stage is the check). Every commit this
# branch adds over origin/main must carry a Signed-off-by line whose email is the
# author's, matched as a FIXED string (an ERE breaks on id+user@users.noreply addresses).
# A lone clone without origin/main skips, saying so; a synced main checks nothing.
echo "==> [app] DCO sign-off (commits not on origin/main)"
dco_signed() { # <author-email> <message>: exit 0 iff a Signed-off-by line names the email
	# With pipefail, grep -q can close a pipe early and turn a match into SIGPIPE.
	local so
	so="$(grep -iE '^Signed-off-by: ' <<<"$2")" || return 1
	grep -qiF "<$1>" <<<"$so"
}
# Put the match before more trailers than fit in a pipe.
dco_signed 'a@example.com' "$(awk 'BEGIN {
	print "Signed-off-by: A <a@example.com>"
	for (i = 0; i < 4096; i++) print "Signed-off-by: B <b@example.com>"
}')" || { echo "FAIL: [app] DCO self-test: early sign-off in a long message rejected"; exit 1; }
dco_signed 'a+b@users.noreply.github.com' 'x

Signed-off-by: A <a+b@users.noreply.github.com>' || { echo "FAIL: [app] DCO self-test: a signed commit was rejected"; exit 1; }
! dco_signed 'a@example.com' 'x

Co-authored-by: A <a@example.com>' || { echo "FAIL: [app] DCO self-test: an unsigned commit passed"; exit 1; }
dco_signed 'c@example.com' "x

$(printf '%01100d' 0)

Signed-off-by: A <a@example.com>
Signed-off-by: B <b@example.com>
Signed-off-by: C <c@example.com>" || { echo "FAIL: [app] DCO self-test: a long message signed last was rejected"; exit 1; }
# hack/dco-exceptions is the reviewed list of commits the check skips, one per line:
# "<full 40-hex sha> <reason of at least 20 characters>"; blank lines and # comments are
# allowed. Every entry is printed as EXEMPT on every run (an exemption nobody sees is an
# exemption nobody reviews), and an entry that is malformed or whose commit is not
# reachable from HEAD (stale) fails the stage, naming it.
dco_exceptions_valid() { # <file> <rev>: exit 0 iff every entry is well formed and reachable from rev; prints each
	local line re='^([0-9a-f]{40})[[:space:]]+([^[:space:]].{18,}[^[:space:]])[[:space:]]*$' skip='^[[:space:]]*(#.*)?$' bad=0
	[ -f "$1" ] || return 0
	while IFS= read -r line || [ -n "$line" ]; do
		[[ $line =~ $skip ]] && continue
		if ! [[ $line =~ $re ]]; then
			echo "    MALFORMED: $line"; bad=1
		elif ! git cat-file -e "${BASH_REMATCH[1]}^{commit}" 2>/dev/null \
			|| ! git merge-base --is-ancestor "${BASH_REMATCH[1]}" "$2" 2>/dev/null; then
			echo "    STALE: ${BASH_REMATCH[1]} is not reachable from $2"; bad=1
		else
			echo "    EXEMPT: $(git rev-parse --short "${BASH_REMATCH[1]}") ${BASH_REMATCH[2]}"
		fi
	done <"$1"
	return "$bad"
}
dco_exempt() { # <file> <sha>: exit 0 iff the file lists the full sha
	[ -f "$1" ] && awk -v s="$2" '"x" $1 == "x" s { found = 1; exit } END { exit !found }' "$1"
}
dco_check() { # <file> <range>: exit 0 iff every non-merge commit in range is signed off or listed; names each that is not
	local sha commits bad=0
	commits="$(git rev-list --no-merges "$2")" || return 1
	for sha in $commits; do
		dco_exempt "$1" "$sha" && continue
		dco_signed "$(git show -s --format='%ae' "$sha")" "$(git show -s --format='%B' "$sha")" \
			|| { echo "    UNSIGNED: $(git show -s --format='%h %s' "$sha")"; bad=1; }
	done
	return "$bad"
}
dco_fixture_config() { export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null; }
dco_fx="$(mktemp -d "${TMPDIR:-/tmp}/dco-exceptions.XXXXXX")"
( # hermetic fixture: m <- u1 (unsigned, listed) <- s (signed) = ok <- u2 (unsigned, unlisted) = bad; m <- z = off
	mkdir "$dco_fx/r" && cd "$dco_fx/r" || exit 1
	dco_fixture_config
	export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
	git init -q . && t="$(git hash-object -t tree -w /dev/null)" \
		&& m="$(git commit-tree -m m "$t")" \
		&& u1="$(git commit-tree -p "$m" -m u1 "$t")" \
		&& s="$(printf 's\n\nSigned-off-by: t <t@example.com>\n' | git commit-tree -p "$u1" "$t")" \
		&& u2="$(git commit-tree -p "$s" -m u2 "$t")" \
		&& z="$(git commit-tree -p "$m" -m z "$t")" \
		&& git update-ref refs/heads/m "$m" && git update-ref refs/heads/ok "$s" && git update-ref refs/heads/bad "$u2" \
		&& printf '# reviewed\n\n%s fixture: an unsigned commit kept on purpose\n' "$u1" >"$dco_fx/listed" \
		&& printf '%s fixture: a commit no branch under test reaches\n' "$z" >"$dco_fx/stale" \
		&& printf '%s short                    \n' "$u1" >"$dco_fx/malformed"
) >/dev/null 2>&1 || { rm -rf "$dco_fx"; echo "FAIL: [app] DCO self-test: could not build the exceptions fixture"; exit 1; }
dco_fx_run() { (cd "$dco_fx/r" && dco_fixture_config && "$@") >/dev/null 2>&1; }
{ dco_fx_run dco_exceptions_valid "$dco_fx/listed" ok && dco_fx_run dco_check "$dco_fx/listed" m..ok; } \
	|| { rm -rf "$dco_fx"; echo "FAIL: [app] DCO self-test: a listed commit was not skipped"; exit 1; }
! dco_fx_run dco_check "$dco_fx/listed" m..missing \
	|| { rm -rf "$dco_fx"; echo "FAIL: [app] DCO self-test: invalid range passed"; exit 1; }
! dco_fx_run dco_check "$dco_fx/listed" m..bad \
	|| { rm -rf "$dco_fx"; echo "FAIL: [app] DCO self-test: an unlisted unsigned commit passed"; exit 1; }
! dco_fx_run dco_exceptions_valid "$dco_fx/stale" ok \
	|| { rm -rf "$dco_fx"; echo "FAIL: [app] DCO self-test: a stale exception passed"; exit 1; }
! dco_fx_run dco_exceptions_valid "$dco_fx/malformed" ok \
	|| { rm -rf "$dco_fx"; echo "FAIL: [app] DCO self-test: a malformed exception passed"; exit 1; }
rm -rf "$dco_fx"
dco_exceptions_valid hack/dco-exceptions HEAD \
	|| { echo "FAIL: [app] fix or remove the hack/dco-exceptions entries above"; exit 1; }
if git rev-parse --verify -q origin/main >/dev/null 2>&1; then
	dco_bad=0
	dco_check hack/dco-exceptions origin/main..HEAD || dco_bad=1
	[ "$dco_bad" = 0 ] || { echo "FAIL: [app] sign off the commits above: git commit -s (see CONTRIBUTING.md)"; exit 1; }
	echo "    sign-off OK ($(git rev-list --no-merges --count origin/main..HEAD) new commit(s))"
else
	echo "    SKIP: no origin/main ref in this clone, nothing to compare against"
fi

echo "app ci: green"
ci_done=1
