#!/usr/bin/env bash
# Copyright The k3sm Authors.
# SPDX-License-Identifier: Apache-2.0
#
# verify-release.sh -- check the app's disk image the way a user receives it.
#
#   hack/release/verify-release.sh <tag> [--repo <owner/name>] [--team-id <TEAMID>]
#                                  [--verify-index-tool <k3sm-verify-index>]
#   hack/release/verify-release.sh --image <file.dmg> --checksums <file>
#                                  [--team-id <TEAMID>]
#   hack/release/verify-release.sh --stable-url [--repo <owner/name>]
#   hack/release/verify-release.sh --self-test [<k3sm.app>]
#
# <tag> downloads k3sm_<version>_darwin_arm64.dmg and k3sm_<version>_checksums.txt
# from the published release (https://github.com/<repo>/releases/download/<tag>/,
# default repo k3sm-io/k3sm, https only, no credential) into a fresh private
# temporary directory, checks them, and removes the directory. --image checks a
# local image against a local checksums file the same way; release.sh
# --rehearsal runs it on the rehearsal image.
#
# A final tag of v0.3.0 or later (the releases that carry a signed release
# index; a release candidate and an earlier tag carry none, and keep checks 1
# to 7 only) also downloads k3sm_<version>_release-index.p7m and its alias
# k3sm_release-index.p7m, and runs checks 8 to 11 below after 1 to 7. It needs
# --team-id, the Team ID the index's signer must belong to, and fails without
# it before any download. The verifier is the app's own k3sm-verify-index,
# built here with swift build -c release --product k3sm-verify-index, or the
# executable --verify-index-tool names.
#
# --stable-url checks the stable link of the LATEST release (network, https
# only, no credential; --self-test drives the same decision from fixtures and
# makes no request). Every one required; any miss is a failure (exit 1):
#   a. the latest release carries k3sm_<v>_darwin_arm64.dmg, the same image
#      under the fixed alias k3sm_darwin_arm64.dmg, and the checksums file
#   b. the checksums file has exactly one line for each image name, with the
#      same sha256
#   c. each image asset's digest, as the API reports it, is that sha256
#   d. a HEAD request for releases/latest/download/k3sm_darwin_arm64.dmg
#      redirects (not followed) to that same tag's alias asset
#   When the latest tag is v0.3.0 or later, also:
#   e. the release carries the index alias k3sm_release-index.p7m, the
#      checksums file has exactly one line for it, and the asset's digest, as
#      the API reports it, is that line's sha256
#   f. a HEAD request for releases/latest/download/k3sm_release-index.p7m
#      redirects (not followed) to that same tag's index alias asset
#
# THE CHECKS, every one required; any miss is a failure (exit 1):
#   1. the image is named exactly k3sm_<version>_darwin_arm64.dmg (a release)
#      or k3sm_<version>_darwin_arm64-unsigned.dmg (a rehearsal); a published
#      release is always the first
#   2. every line of the checksums file is `<sha256>  <name>`, exactly one line
#      names the image, and its sha256 is the image's
#   3. a release image is Developer ID signed: codesign --verify --strict
#      against the Developer ID requirement for its Team ID (and --team-id,
#      when given), spctl -a -t open --context context:primary-signature, and
#      stapler validate. A rehearsal image is unsigned, so --team-id fails it
#   4. nothing is mounted unless 1 to 3 pass. hdiutil verify is not run: the
#      checksum already binds the bytes to the published line, make-dmg.sh
#      verifies the image when it builds it, and attach rejects a malformed one
#   5. attached read-only, without browsing, at a private mount point: the
#      volume is named k3sm; its root holds exactly k3sm.app and an
#      Applications symlink to /Applications (and at most a .fseventsd
#      directory)
#   6. k3sm.app: bundle id io.k3sm.app (io.k3sm.app.rehearsal for a rehearsal),
#      CFBundleShortVersionString and CFBundleVersion equal to the version's
#      core (1.2.3 for 1.2.3-rc.1), no K3smTeamID key in Info.plist, and
#      codesign --verify --strict --deep passes, and no file in the bundle
#      has more than one link: the administrator swap refuses a hard link
#      (AdminSwapEngine.isSafeTree, Sources/K3smSwap/AdminSwap.swift). A find
#      that fails, on an unreadable directory for one, fails the check
#   7. a release app is signed by the image's Developer ID team, verifies
#      against its requirement with --deep, passes stapler validate, and
#      holds exactly that Team ID as its compiled pin; a rehearsal app is
#      ad-hoc (Signature=adhoc, no Authority, no Team ID) and holds no pin
# A <tag> that is a final of v0.3.0 or later, past 1 to 7:
#   8. the checksums file has exactly one line for k3sm_<version>_release-index.p7m
#      and one for k3sm_release-index.p7m, with the same sha256, and each
#      downloaded file hashes to it
#   9. the alias is byte-equal to the versioned index
#  10. k3sm-verify-index <index> --team-id <TEAMID> --kind stable --expect-tag
#      <tag> exits 0 (its output captured whole, never through a pipe)
#  11. the fields it prints name this release: image.name, image.sha256 and
#      image.size are the downloaded image's name, sha256 and size;
#      archive.name and archive.sha256 are the name and sha256 of the one
#      checksums line for k3sm_<version>_darwin_arm64.tar.gz; p7m.sha256 is
#      the downloaded index's sha256
#
# The image is detached on every exit path; a failed detach is a failure.
# This script signs nothing, notarizes nothing, reads no keychain and uploads
# nothing.
#
# --self-test needs no network and takes about half a minute. It builds the
# good rehearsal image with make-dmg.sh around <k3sm.app> when given (a
# rehearsal app, for example hack/build-app.sh --rehearsal output) or around a
# fixture app, and checks that it passes. Each broken image is a copy of that
# layout with one thing wrong (no Applications link, a link elsewhere, an
# extra root entry, the wrong volume name, a modified app), built with hdiutil
# makehybrid, which takes a fraction of a second where hdiutil create takes
# five; the checksum, name and signature cases reuse the good image. Each must
# fail. The Developer ID branch runs against fake codesign, spctl and stapler.
# The release index checks run against fixture assets and a fake
# k3sm-verify-index (no build, no signature, no network).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
APP_ROOT="$(cd "$HERE/../.." && pwd)"
MAKE_DMG="$HERE/make-dmg.sh"
CHECK_TEAM_PIN="$APP_ROOT/hack/check-team-pin.sh"

DEFAULT_REPO=k3sm-io/k3sm
VOLUME_NAME=k3sm
BUNDLE_ID=io.k3sm.app
REHEARSAL_BUNDLE_ID=io.k3sm.app.rehearsal
TEAM_PIN_MARKER='k3sm-team-id-pin:'
# The protocols curl may use, for the request and any redirect. The self-test
# serves its fixtures from file:// in a subshell of its own.
CURL_PROTO='=https'

die() { echo "verify-release: $*" >&2; exit 1; }
usage() { sed -n '7,12p' "$0" | sed 's/^# //' >&2; exit 2; }

valid_version() { [[ "$1" =~ ^v(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-rc\.[0-9]{1,4})?$ ]]; }
core_version() { local v="${1#v}"; printf '%s' "${v%-rc.*}"; }
sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
image_name() { printf 'k3sm_%s_darwin_arm64.dmg' "${1#v}"; }
checksums_name() { printf 'k3sm_%s_checksums.txt' "${1#v}"; }
# The release index (a final of v0.3.0 or later): its versioned name, its fixed
# alias, and the tarball name its archive fields must match. The tag helpers
# mirror release.sh's.
INDEX_ALIAS=k3sm_release-index.p7m
index_name() { printf 'k3sm_%s_release-index.p7m' "${1#v}"; }
archive_name() { printf 'k3sm_%s_darwin_arm64.tar.gz' "${1#v}"; }
# is_rc <tag>: the tag is a release candidate.
is_rc() { [[ "$1" =~ -rc\.[0-9]+$ ]]; }
# version_lt <a> <b>: the core version of tag a is below that of tag b.
version_lt() {
	local va vb i
	IFS=. read -r -a va <<<"$(core_version "$1")"
	IFS=. read -r -a vb <<<"$(core_version "$2")"
	for i in 0 1 2; do
		[ "$((10#${va[i]}))" -eq "$((10#${vb[i]}))" ] || { [ "$((10#${va[i]}))" -lt "$((10#${vb[i]}))" ]; return; }
	done
	return 1
}
# index_step <tag>: the release carries a signed release index, exactly when
# the tag is a final release of v0.3.0 or later.
index_step() { valid_version "$1" && ! is_rc "$1" && ! version_lt "$1" v0.3.0; }
# sums_count <checksums> <name> / sums_sha <checksums> <name>: how many lines
# name exactly <name>, and the sha256 field of those lines.
sums_count() { awk -v n="$2" 'substr($0, 67) == n { c++ } END { print c + 0 }' "$1"; }
sums_sha() { awk -v n="$2" 'substr($0, 67) == n { print substr($0, 1, 64) }' "$1"; }
# The k3sm-verify-index executable --verify-index-tool names; empty builds it.
VERIFY_INDEX_TOOL=""

# parse_image_name <basename>: prints "<tag> release" or "<tag> rehearsal" for
# the two closed names; fails for any other name.
parse_image_name() {
	local tag kind=release
	[[ "$1" =~ ^k3sm_([0-9][0-9.]*(-rc\.[0-9]+)?)_darwin_arm64(-unsigned)?\.dmg$ ]] || return 1
	tag="v${BASH_REMATCH[1]}"
	[ -z "${BASH_REMATCH[3]}" ] || kind=rehearsal
	valid_version "$tag" || return 1
	printf '%s %s\n' "$tag" "$kind"
}

# signature_kind: reads `codesign -dv` output on stdin and prints adhoc,
# developer-id:<TEAMID>, unsigned or other. Ad-hoc is Signature=adhoc with no
# Authority and no Team ID; Developer ID is a first Authority of "Developer ID
# Application: ... (<TEAMID>)" with TeamIdentifier=<TEAMID>.
signature_kind() {
	local info first team
	info="$(cat)"
	if grep -q 'is not signed at all' <<<"$info"; then echo unsigned; return 0; fi
	team="$(sed -n 's/^TeamIdentifier=//p' <<<"$info" | head -1)"
	first="$(sed -n 's/^Authority=//p' <<<"$info" | head -1)"
	if grep -qx 'Signature=adhoc' <<<"$info" && [ -z "$first" ] && { [ -z "$team" ] || [ "$team" = "not set" ]; }; then
		echo adhoc
	elif [[ "$team" =~ ^[A-Z0-9]{10}$ ]] && [[ "$first" == "Developer ID Application: "*" ($team)" ]]; then
		echo "developer-id:$team"
	else
		echo other
	fi
}

developer_id_requirement() {
	printf 'anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "%s"' "$1"
}

# checksums_problems <checksums-file> <image>: prints every problem.
checksums_problems() {
	local sums="$1" img="$2" name rc=0 bad lines want
	name="$(basename "$img")"
	if [ -L "$sums" ] || [ ! -f "$sums" ]; then echo "    no checksums file at $sums"; return 1; fi
	bad="$(sed -E '/^[0-9a-f]{64}  [A-Za-z0-9._+-]+$/d' "$sums")"
	[ -z "$bad" ] || { echo "    $(basename "$sums") holds a line that is not '<sha256>  <name>':"; printf '%s\n' "$bad" | head -5 | sed 's/^/      /'; rc=1; }
	lines="$(awk -v n="$name" 'substr($0, 67) == n' "$sums")"
	case "$(printf '%s' "$lines" | grep -c .)" in
	1)
		want="${lines%%  *}"
		[ "$want" = "$(sha256_of "$img")" ] ||
			{ echo "    the sha256 of $name is $(sha256_of "$img"), not $want as $(basename "$sums") lists"; rc=1; }
		;;
	0) echo "    $(basename "$sums") has no line for $name"; rc=1 ;;
	*) echo "    $(basename "$sums") has more than one line for $name"; rc=1 ;;
	esac
	return "$rc"
}

# team_stamps <executable>: how many compiled Team ID stamps it holds.
team_stamps() {
	{ LC_ALL=C grep -ao "${TEAM_PIN_MARKER}[[:print:]][[:print:]]*" "$1" || true; } | sed '/^$/d' | wc -l | tr -d ' '
}

# app_problems <app> <tag> <kind> <team>: the mounted app, as step 6 and 7 of
# the header. <team> is the image's Developer ID team (release) or empty.
app_problems() {
	local app="$1" tag="$2" kind="$3" team="$4" rc=0 plist want v key bundle info sig exe linked
	plist="$app/Contents/Info.plist"
	exe="$app/Contents/MacOS/k3sm-app"
	if [ -L "$app" ] || [ ! -d "$app" ] || [ ! -f "$plist" ]; then echo "    no app bundle at k3sm.app"; return 1; fi
	bundle="$BUNDLE_ID"
	[ "$kind" = release ] || bundle="$REHEARSAL_BUNDLE_ID"
	v="$(plutil -extract CFBundleIdentifier raw -o - "$plist" 2>/dev/null || true)"
	[ "$v" = "$bundle" ] || { echo "    the app's CFBundleIdentifier is '$v', not '$bundle'"; rc=1; }
	want="$(core_version "$tag")"
	for key in CFBundleShortVersionString CFBundleVersion; do
		v="$(plutil -extract "$key" raw -o - "$plist" 2>/dev/null || true)"
		[ "$v" = "$want" ] || { echo "    the app's $key is '$v', not '$want' (the version of $tag)"; rc=1; }
	done
	if plutil -extract K3smTeamID raw -o - "$plist" >/dev/null 2>&1; then
		echo "    the app's Info.plist carries K3smTeamID; the Team ID comes only from the compiled pin"; rc=1
	fi
	codesign --verify --strict --deep "$app" >/dev/null 2>&1 ||
		{ echo "    codesign --verify --strict --deep rejects k3sm.app"; rc=1; }
	# The administrator swap refuses a hard link (AdminSwapEngine.isSafeTree,
	# Sources/K3smSwap/AdminSwap.swift). A find that cannot read the whole
	# tree proves nothing, so its failure is a failure here too.
	# Stdout (the linked files) and stderr (find's own words) stay apart: a
	# warning on a find that succeeded must not read as a hard link, and a
	# find that wrote to stderr or failed has not proven the tree clean.
	local ferr find_rc=0
	ferr="$(mktemp "${TMPDIR:-/tmp}/verify-release-find.XXXXXX")"
	linked="$(find "$app" -type f -links +1 -print 2>"$ferr")" || find_rc=$?
	if [ "$find_rc" != 0 ] || [ -s "$ferr" ]; then
		echo "    find could not check k3sm.app for hard links (exit $find_rc):"; sed 's/^/      /' "$ferr"; rc=1
	fi
	rm -f "$ferr"
	[ -z "$linked" ] || { echo "    k3sm.app holds a hard link (${linked%%$'\n'*}); the administrator swap refuses one"; rc=1; }
	info="$(codesign -dv "$app" 2>&1 || true)"
	sig="$(signature_kind <<<"$info")"
	[ -f "$exe" ] || { echo "    k3sm.app has no Contents/MacOS/k3sm-app"; return 1; }
	if [ "$kind" = release ]; then
		if [ "$sig" != "developer-id:$team" ]; then
			echo "    k3sm.app is signed $sig, not by the image's Developer ID team $team"; return 1
		fi
		codesign --verify --strict --deep -R="$(developer_id_requirement "$team")" "$app" >/dev/null 2>&1 ||
			{ echo "    codesign --verify --strict --deep rejects k3sm.app against the Developer ID requirement for $team"; rc=1; }
		xcrun stapler validate "$app" >/dev/null 2>&1 || { echo "    stapler validate rejects k3sm.app"; rc=1; }
		bash "$CHECK_TEAM_PIN" "$exe" "$team" >/dev/null 2>&1 ||
			{ echo "    k3sm.app is not pinned to exactly the Team ID $team"; rc=1; }
	else
		[ "$sig" = adhoc ] || { echo "    the rehearsal k3sm.app is signed $sig, not ad-hoc"; rc=1; }
		[ "$(team_stamps "$exe")" = 0 ] || { echo "    the rehearsal k3sm.app holds a compiled Team ID stamp"; rc=1; }
	fi
	return "$rc"
}

# root_problems <mount point>: step 5 of the header, past the attach.
root_problems() {
	local root="$1" rc=0 entries vol
	vol="$(diskutil info -plist "$root" 2>/dev/null | plutil -extract VolumeName raw -o - - 2>/dev/null || true)"
	[ "$vol" = "$VOLUME_NAME" ] || { echo "    the volume is named '$vol', not '$VOLUME_NAME'"; rc=1; }
	entries="$(cd "$root" && find . -mindepth 1 -maxdepth 1 | sed 's|^\./||' | LC_ALL=C sort)"
	if [ -e "$root/.fseventsd" ] || [ -L "$root/.fseventsd" ]; then
		if [ -L "$root/.fseventsd" ] || [ ! -d "$root/.fseventsd" ]; then
			echo "    .fseventsd in the image is not a directory"; rc=1
		fi
		entries="$(printf '%s\n' "$entries" | grep -vxF .fseventsd || true)"
	fi
	[ "$entries" = $'Applications\nk3sm.app' ] ||
		{ echo "    the image root holds [${entries//$'\n'/, }], not exactly [Applications, k3sm.app]"; rc=1; }
	if [ ! -L "$root/Applications" ] || [ "$(readlink "$root/Applications")" != /Applications ]; then
		echo "    Applications in the image is not a symlink to /Applications"; rc=1
	fi
	return "$rc"
}

# temp_dir <name>: a fresh private directory under TMPDIR. A bare `mktemp -d`
# does not do this on macOS: it reads _CS_DARWIN_USER_TEMP_DIR first and uses
# TMPDIR only when that is unavailable, so it always lands in the system temp
# folder, whatever a caller exported.
temp_dir() {
	local root="${TMPDIR:-/tmp}"
	mktemp -d "${root%/}/$1.XXXXXX"
}

# detach_retrying <mount-point>: detach, forcing and retrying while the volume
# is busy, as it can be for a moment after a mount or under load.
detach_retrying() {
	local wait
	hdiutil detach -quiet "$1" >/dev/null 2>&1 && return 0
	for wait in 0 1 2; do
		sleep "$wait"
		hdiutil detach -quiet -force "$1" >/dev/null 2>&1 && return 0
	done
	return 1
}

# image_problems <image> <checksums> <team-pin>: every check of the header.
# Prints every problem; zero only when all pass. It is a subshell so its EXIT
# trap (the detach) is its own.
#
# The mount point is a child of a private work dir, never a direct child of a
# temp root: each mount and unmount makes Finder sync the mount point's parent,
# and a temp folder holds tens of thousands of entries.
image_problems() (
	local img="$1" sums="$2" pin="$3" rc=0 parsed tag kind team="" info sig
	work="" mnt="" attached=0 attaching=0
	# is_mounted: something other than the work dir's volume is at the mount point.
	is_mounted() {
		[ -d "$mnt" ] && [ "$(stat -f %d "$mnt")" != "$(stat -f %d "$work")" ]
	}
	# detach looks at the mount point as well as at attached, because the flag
	# can be wrong: a signal during hdiutil attach, or an attach that reports a
	# failure after it mounted, leaves a volume the flag never heard of. After a
	# signal the mount can still be on its way, so it waits for it briefly. It
	# removes only with rmdir, and keeps both directories when the volume stays:
	# nothing here may recurse into a mounted image.
	detach() {
		local wait
		[ -n "$work" ] || return 0
		if [ "$attaching" = 1 ]; then
			for wait in 1 2 3; do
				is_mounted && break
				sleep 1
			done
		fi
		if { [ "$attached" = 1 ] || is_mounted; } && ! detach_retrying "$mnt"; then
			echo "    hdiutil could not detach the image at $mnt; run: hdiutil detach -force $mnt"
			attached=0 attaching=0 work="" mnt=""
			return 1
		fi
		rmdir "$mnt" 2>/dev/null || true
		rmdir "$work" 2>/dev/null || true
		attached=0 attaching=0 work="" mnt=""
	}
	trap 'detach || exit 1' EXIT
	trap 'detach; exit 129' HUP
	trap 'detach; exit 130' INT TERM

	if [ -L "$img" ] || [ ! -f "$img" ]; then echo "    no image file at $img"; exit 1; fi
	parsed="$(parse_image_name "$(basename "$img")")" ||
		{ echo "    $(basename "$img") is not named k3sm_<version>_darwin_arm64.dmg (or -unsigned.dmg for a rehearsal)"; exit 1; }
	tag="${parsed% *}" kind="${parsed#* }"
	checksums_problems "$sums" "$img" || { echo "    the image is not mounted: its checksum does not match"; exit 1; }

	if [ "$kind" = release ]; then
		info="$(codesign -dv "$img" 2>&1 || true)"
		sig="$(signature_kind <<<"$info")"
		case "$sig" in
		developer-id:*) team="${sig#developer-id:}" ;;
		*) echo "    the image is signed $sig, not with a Developer ID; a release image must be"; exit 1 ;;
		esac
		[ -z "$pin" ] || [ "$team" = "$pin" ] || { echo "    the image is signed by team $team, not --team-id $pin"; rc=1; }
		codesign --verify --strict -R="$(developer_id_requirement "$team")" "$img" >/dev/null 2>&1 ||
			{ echo "    codesign --verify --strict rejects the image against the Developer ID requirement for $team"; rc=1; }
		spctl -a -t open --context context:primary-signature "$img" >/dev/null 2>&1 ||
			{ echo "    spctl -a -t open --context context:primary-signature rejects the image"; rc=1; }
		xcrun stapler validate "$img" >/dev/null 2>&1 || { echo "    stapler validate rejects the image"; rc=1; }
		[ "$rc" = 0 ] || { echo "    the image is not mounted: its signature fails"; exit 1; }
	elif [ -n "$pin" ]; then
		echo "    --team-id $pin names a team, but $(basename "$img") is a rehearsal image with none"; exit 1
	fi

	# errexit is off in the caller's command substitution: a failed mktemp must
	# stop here, named, not leave the mount point at /mnt.
	if ! work="$(temp_dir verify-release)"; then
		work=""
		echo "    cannot create a temp dir: mktemp failed under ${TMPDIR:-/tmp}; the image is not mounted"
		exit 1
	fi
	chmod 700 "$work"
	mnt="$work/mnt"
	mkdir -m 700 "$mnt"
	attaching=1
	if ! hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mnt" "$img" >/dev/null 2>&1; then
		attaching=0
		echo "    hdiutil cannot attach the image read-only"
		exit 1
	fi
	attaching=0 attached=1
	root_problems "$mnt" || rc=1
	app_problems "$mnt/k3sm.app" "$tag" "$kind" "$team" || rc=1
	detach || rc=1
	exit "$rc"
)

# verify_image <image> <checksums> <team-pin>: print the verdict.
verify_image() {
	local problems name
	name="$(basename "$1")"
	if problems="$(image_problems "$1" "$2" "$3")"; then
		echo "verify-release: ok $name sha256 $(sha256_of "$1")"
		return 0
	fi
	echo "verify-release: FAIL $name" >&2
	printf '%s\n' "$problems" >&2
	return 1
}

# verify_index_tool: print the path of k3sm-verify-index, the one
# --verify-index-tool names or the one swift build makes in this repo (its log
# on stderr).
verify_index_tool() {
	local flags=(-c release) bin
	if [ -n "$VERIFY_INDEX_TOOL" ]; then printf '%s' "$VERIFY_INDEX_TOOL"; return 0; fi
	[ "${K3SM_SWIFTPM_DISABLE_SANDBOX:-}" != 1 ] || flags+=(--disable-sandbox)
	(cd "$APP_ROOT" && swift build "${flags[@]}" --product k3sm-verify-index) >&2 || return 1
	bin="$(cd "$APP_ROOT" && swift build "${flags[@]}" --show-bin-path)" || return 1
	[ -f "$bin/k3sm-verify-index" ] && [ -x "$bin/k3sm-verify-index" ] || return 1
	printf '%s/k3sm-verify-index' "$bin"
}

# index_line <output> <key>: the value of the one `<key>: <value>` line of a
# k3sm-verify-index run; fails unless exactly one line carries the key.
index_line() {
	awk -v k="$2: " 'index($0, k) == 1 { v = substr($0, length(k) + 1); n++ } END { if (n != 1) exit 1; print v }' <<<"$1"
}

# index_problems <dir> <tag> <team-id> <verifier>: checks 8 to 11 of the header
# on what verify_tag downloaded into <dir> (the checksums file, the image, the
# index and its alias). Prints every problem; zero only when all pass.
index_problems() {
	local d="$1" tag="$2" pin="$3" tool="$4" rc=0 sums img idx n count line want="" out vrc key got
	sums="$d/$(checksums_name "$tag")"
	img="$d/$(image_name "$tag")"
	idx="$(index_name "$tag")"
	if [ -z "$pin" ]; then echo "    $tag carries a signed release index; checking it needs --team-id <TEAMID>"; return 1; fi
	for n in "$sums" "$img" "$d/$idx" "$d/$INDEX_ALIAS"; do
		if [ -L "$n" ] || [ ! -f "$n" ]; then echo "    no file at $n"; return 1; fi
	done
	# 8: one checksums line each, the same sha256, and each file hashes to it.
	for n in "$idx" "$INDEX_ALIAS"; do
		count="$(sums_count "$sums" "$n")"
		if [ "$count" != 1 ]; then
			echo "    $(basename "$sums") has $count lines for $n, not exactly one"; rc=1
			continue
		fi
		line="$(sums_sha "$sums" "$n")"
		[[ "$line" =~ ^[0-9a-f]{64}$ ]] || { echo "    the checksums line for $n is not a sha256"; rc=1; continue; }
		if [ -z "$want" ]; then want="$line"; elif [ "$line" != "$want" ]; then
			echo "    $INDEX_ALIAS and $idx list different sha256 values ($line, $want)"; rc=1
		fi
		got="$(sha256_of "$d/$n")"
		[ "$got" = "$line" ] || { echo "    the sha256 of $n is $got, not $line as $(basename "$sums") lists"; rc=1; }
	done
	# 9: the alias is the same bytes.
	cmp -s "$d/$idx" "$d/$INDEX_ALIAS" || { echo "    $INDEX_ALIAS is not byte-equal to $idx"; rc=1; }
	# 10: the app's verifier accepts it. Captured whole: a pipe would hide its exit.
	vrc=0
	out="$("$tool" "$d/$idx" --team-id "$pin" --kind stable --expect-tag "$tag" 2>"$d/verify-index.err")" || vrc=$?
	if [ "$vrc" != 0 ]; then
		echo "    k3sm-verify-index rejects $idx (exit $vrc):"
		LC_ALL=C tr -cd '[:print:]\n' <"$d/verify-index.err" | head -3 | cut -c1-200 | sed 's/^/      /'
		return 1
	fi
	# 11: the fields it printed name this release.
	local archive arch_sha=""
	archive="$(archive_name "$tag")"
	count="$(sums_count "$sums" "$archive")"
	if [ "$count" = 1 ]; then arch_sha="$(sums_sha "$sums" "$archive")"; else
		echo "    $(basename "$sums") has $count lines for $archive, not exactly one"; rc=1
	fi
	set -- "image.name=$(basename "$img")" "image.sha256=$(sha256_of "$img")" "image.size=$(stat -f %z "$img")" \
		"archive.name=$archive" "archive.sha256=$arch_sha" "p7m.sha256=$(sha256_of "$d/$idx")"
	for want in "$@"; do
		key="${want%%=*}" want="${want#*=}"
		if ! got="$(index_line "$out" "$key")"; then
			echo "    k3sm-verify-index printed no single $key line"; rc=1
		elif [ "$got" != "$want" ]; then
			echo "    the verified index's $key is '$(LC_ALL=C tr -cd '[:print:]' <<<"$got" | cut -c1-200)', not '$want'"; rc=1
		fi
	done
	return "$rc"
}

# fetch <url> <out>
fetch() {
	curl -fsSL --proto "$CURL_PROTO" --proto-redir "$CURL_PROTO" --retry 2 -o "$2" "$1" 2>/dev/null
}

# verify_tag <tag> <base-url> <team-pin>: download the image and the checksums
# file from <base-url>/ into a fresh private directory, verify, remove it.
verify_tag() (
	local tag="$1" base="$2" pin="$3" d img sums idx=0 n tool problems
	! index_step "$tag" || idx=1
	if [ "$idx" = 1 ] && [ -z "$pin" ]; then
		echo "verify-release: FAIL $tag carries a signed release index; checking it needs --team-id <TEAMID> (nothing was downloaded)" >&2
		exit 1
	fi
	d="$(temp_dir verify-release-dl)"
	chmod 700 "$d"
	trap 'rm -rf "$d"' EXIT
	img="$(image_name "$tag")"
	sums="$(checksums_name "$tag")"
	fetch "$base/$sums" "$d/$sums" || { echo "verify-release: FAIL cannot download $base/$sums" >&2; exit 1; }
	fetch "$base/$img" "$d/$img" || { echo "verify-release: FAIL cannot download $base/$img (does the release carry a disk image?)" >&2; exit 1; }
	if [ "$idx" = 1 ]; then
		for n in "$(index_name "$tag")" "$INDEX_ALIAS"; do
			fetch "$base/$n" "$d/$n" ||
				{ echo "verify-release: FAIL cannot download $base/$n (a final of v0.3.0 or later carries the release index $n)" >&2; exit 1; }
		done
	fi
	verify_image "$d/$img" "$d/$sums" "$pin" || exit 1
	[ "$idx" = 1 ] || exit 0
	tool="$(verify_index_tool)" || { echo "verify-release: FAIL could not build k3sm-verify-index" >&2; exit 1; }
	if problems="$(index_problems "$d" "$tag" "$pin" "$tool")"; then
		echo "verify-release: ok $(index_name "$tag") and $INDEX_ALIAS sha256 $(sha256_of "$d/$INDEX_ALIAS"), verified for team $pin"
		exit 0
	fi
	echo "verify-release: FAIL the release index of $tag" >&2
	printf '%s\n' "$problems" >&2
	exit 1
)

# ---- the stable link ------------------------------------------------------------------
STABLE_NAME=k3sm_darwin_arm64.dmg

# release_facts <release.json>: prints the tag on line 1 and one
# "<asset name> <sha256 digest or ->" line per asset.
release_facts() {
	/usr/bin/python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1]))
print(r.get("tag_name", ""))
for a in r.get("assets", []):
    d = a.get("digest") or "-"
    print(a.get("name", ""), d[7:] if d.startswith("sha256:") else d)
' "$1"
}

# stable_problems <repo> <release.json> <checksums> <location> [<index-location>]:
# prints every problem of the --stable-url header; zero only when all pass.
# <location> is the Location header of the HEAD request for the latest/download
# alias, <index-location> that of the index alias (e and f, for a latest tag of
# v0.3.0 or later only).
stable_problems() {
	local repo="$1" json="$2" sums="$3" loc="$4" iloc="${5:-}" rc=0 facts tag img n line count want digest
	facts="$(release_facts "$json" 2>/dev/null)" || { echo "    the release JSON does not parse"; return 1; }
	tag="$(sed -n 1p <<<"$facts")"
	valid_version "$tag" || { echo "    the latest release's tag '$tag' is not vMAJOR.MINOR.PATCH[-rc.N]"; return 1; }
	img="$(image_name "$tag")"
	for n in "$img" "$STABLE_NAME" "$(checksums_name "$tag")"; do
		sed 1d <<<"$facts" | awk -v n="$n" '$1 == n { f = 1 } END { exit !f }' ||
			{ echo "    the release $tag has no asset $n"; rc=1; }
	done
	if [ -L "$sums" ] || [ ! -f "$sums" ]; then
		echo "    no checksums file at $sums"; rc=1
	else
		want=""
		for n in "$img" "$STABLE_NAME"; do
			line="$(awk -v n="$n" 'substr($0, 67) == n' "$sums")"
			count="$(printf '%s' "$line" | grep -c . || true)"
			if [ "$count" != 1 ]; then
				echo "    $(basename "$sums") has $count lines for $n, not exactly one"; rc=1
				continue
			fi
			line="${line%%  *}"
			[[ "$line" =~ ^[0-9a-f]{64}$ ]] || { echo "    the line for $n is not a sha256"; rc=1; continue; }
			if [ -z "$want" ]; then want="$line"; elif [ "$line" != "$want" ]; then
				echo "    $STABLE_NAME and $img list different sha256 values ($line, $want)"; rc=1
			fi
			digest="$(sed 1d <<<"$facts" | awk -v n="$n" '$1 == n { print $2 }')"
			[ "$digest" = "$line" ] || { echo "    the release's digest for $n is '$digest', not $line as the checksums list"; rc=1; }
		done
	fi
	loc="${loc%$'\r'}"
	if [ "$loc" != "https://github.com/$repo/releases/download/$tag/$STABLE_NAME" ] &&
		[ "$loc" != "/$repo/releases/download/$tag/$STABLE_NAME" ]; then
		echo "    the latest/download alias redirects to '$loc', not to the $tag asset $STABLE_NAME"; rc=1
	fi
	index_step "$tag" || return "$rc"
	# e: the index alias, its one checksums line and its digest.
	if ! sed 1d <<<"$facts" | awk -v n="$INDEX_ALIAS" '$1 == n { f = 1 } END { exit !f }'; then
		echo "    the release $tag has no asset $INDEX_ALIAS"; rc=1
	elif [ -f "$sums" ] && [ ! -L "$sums" ]; then
		count="$(sums_count "$sums" "$INDEX_ALIAS")"
		if [ "$count" != 1 ]; then
			echo "    $(basename "$sums") has $count lines for $INDEX_ALIAS, not exactly one"; rc=1
		else
			line="$(sums_sha "$sums" "$INDEX_ALIAS")"
			digest="$(sed 1d <<<"$facts" | awk -v n="$INDEX_ALIAS" '$1 == n { print $2 }')"
			[ "$digest" = "$line" ] || { echo "    the release's digest for $INDEX_ALIAS is '$digest', not $line as the checksums list"; rc=1; }
		fi
	fi
	# f: the latest/download index link names this tag's alias.
	iloc="${iloc%$'\r'}"
	if [ "$iloc" != "https://github.com/$repo/releases/download/$tag/$INDEX_ALIAS" ] &&
		[ "$iloc" != "/$repo/releases/download/$tag/$INDEX_ALIAS" ]; then
		echo "    releases/latest/download/$INDEX_ALIAS redirects to '$iloc', not to the $tag asset $INDEX_ALIAS"; rc=1
	fi
	return "$rc"
}

# verify_stable <repo>: fetch the latest release, its checksums file and the
# alias redirect into a private directory, then decide.
verify_stable() (
	local repo="$1" d tag problems loc iloc=""
	d="$(temp_dir verify-release-dl)"
	chmod 700 "$d"
	trap 'rm -rf "$d"' EXIT
	fetch "https://api.github.com/repos/$repo/releases/latest" "$d/release.json" ||
		{ echo "verify-release: FAIL cannot read the latest release of $repo" >&2; exit 1; }
	tag="$(release_facts "$d/release.json" | sed -n 1p)"
	valid_version "$tag" || { echo "verify-release: FAIL the latest release's tag '$tag' is not a version" >&2; exit 1; }
	fetch "https://github.com/$repo/releases/download/$tag/$(checksums_name "$tag")" "$d/sums.txt" ||
		{ echo "verify-release: FAIL cannot download the checksums file of $tag" >&2; exit 1; }
	loc="$(curl -sS -I --proto "$CURL_PROTO" --max-redirs 0 --retry 2 "https://github.com/$repo/releases/latest/download/$STABLE_NAME" 2>/dev/null |
		awk 'tolower($1) == "location:" { print $2 }' | tail -1 || true)"
	if index_step "$tag"; then
		iloc="$(curl -sS -I --proto "$CURL_PROTO" --max-redirs 0 --retry 2 "https://github.com/$repo/releases/latest/download/$INDEX_ALIAS" 2>/dev/null |
			awk 'tolower($1) == "location:" { print $2 }' | tail -1 || true)"
	fi
	if problems="$(stable_problems "$repo" "$d/release.json" "$d/sums.txt" "$loc" "$iloc")"; then
		echo "verify-release: ok stable $STABLE_NAME is $tag"
		return 0
	fi
	echo "verify-release: FAIL the stable link of $tag" >&2
	printf '%s\n' "$problems" >&2
	return 1
)

# ---- self-test ----------------------------------------------------------------------
# mount_parent_problem <mount-point>: fail when the mount point is a direct child
# of a temp root (the system temp folder, TMPDIR or /tmp).
mount_parent_problem() {
	local parent root
	parent="$(dirname "$1")"
	parent="${parent#/private}"
	for root in "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)" "${TMPDIR:-}" /tmp; do
		[ -n "$root" ] || continue
		root="${root%/}"
		root="${root#/private}"
		if [ "$parent" = "$root" ]; then
			echo "$1 is directly under a temp root"
			return 1
		fi
	done
}

# info_dir <dir>: the form of <dir> to look for in hdiutil info. /var and /tmp
# are links into /private, and hdiutil info can print either spelling, so this
# drops a leading /private: the result is found inside both.
info_dir() {
	local d="${1%/}"
	printf '%s/' "${d#/private}"
}

# detach_fixture_images <dir>: detach any image attached from under <dir>. A
# self-test that ended early must not leave its fixture attached after its
# EXIT trap has deleted the image file.
detach_fixture_images() {
	local info dev
	info="$(hdiutil info 2>/dev/null)" || return 0
	while IFS= read -r dev; do
		hdiutil detach -quiet -force "$dev" >/dev/null 2>&1 || echo "verify-release: could not detach the fixture at $dev; run: hdiutil detach -force $dev" >&2
	done < <(awk -v dir="$(info_dir "$1")" '/^image-path/ { inside = index($0, dir) > 0 } inside && /^\/dev\/disk/ { print $1; inside = 0 }' <<<"$info")
}

# selftest_cleanup <dir>: the self-test's EXIT trap. It detaches first, then
# removes <dir> only when hdiutil info names nothing under it (an image or a
# mount point): rm -rf must never recurse into a volume whose forced detach
# failed. A dir it cannot clear is kept, and named.
selftest_cleanup() {
	local info
	[ -n "$1" ] && [ -d "$1" ] || return 0
	detach_fixture_images "$1"
	if ! info="$(hdiutil info 2>/dev/null)"; then
		echo "verify-release: hdiutil info failed, so $1 may hold a mount; not removing it" >&2
		return 0
	fi
	if grep -F "$(info_dir "$1")" <<<"$info" >/dev/null; then
		echo "verify-release: an image under $1 is still attached; not removing it (see hdiutil info)" >&2
		return 0
	fi
	rm -rf "$1"
}

# shellcheck disable=SC2016 # each case's assertion is a single-quoted string for eval
self_test() {
	local given="${1:-}" T passes=0 fails=0 rc ver tag app good
	T="$(temp_dir verify-release-selftest)"
	SELFTEST_TMP="$T"
	# The trap drops the hdiutil stub below first: it reads this function's
	# locals, which are gone by the time the trap runs.
	trap 'unset -f hdiutil; selftest_cleanup "$SELFTEST_TMP"' EXIT
	ok() { echo "  ok   $1"; passes=$((passes + 1)); }
	bad() { echo "  FAIL $1"; fails=$((fails + 1)); sed 's/^/       /' "$T/out" 2>/dev/null || true; }
	# expect <name> <want-rc> <grep-pattern> <command...>
	expect() {
		local name="$1" want="$2" pat="$3"
		shift 3
		rc=0
		"$@" >"$T/out" 2>&1 || rc=$?
		if [ "$rc" = "$want" ] && { [ -z "$pat" ] || grep -q -- "$pat" "$T/out"; }; then ok "$name"; else bad "$name (exit $rc)"; fi
	}

	# fixture_app <dir> <bundle-id> <version>: a minimal ad-hoc signed bundle
	# whose executable is a copy of /usr/bin/true.
	fixture_app() {
		local a="$1/k3sm.app"
		mkdir -p "$a/Contents/MacOS" "$a/Contents/Resources"
		cp /usr/bin/true "$a/Contents/MacOS/k3sm-app"
		cat >"$a/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>k3sm-app</string>
<key>CFBundleIdentifier</key><string>$2</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$3</string>
<key>CFBundleVersion</key><string>$3</string>
</dict></plist>
EOF
		printf 'fixture\n' >"$a/Contents/Resources/notes.txt"
		codesign --force --sign - --timestamp=none "$a/Contents/MacOS/k3sm-app" >/dev/null 2>&1
		codesign --force --sign - --timestamp=none "$a" >/dev/null 2>&1
	}
	# raw_image <srcdir> <out> [volname]: an image of exactly <srcdir>.
	raw_image() {
		mkdir -p "$(dirname "$2")"
		hdiutil makehybrid -quiet -hfs -hfs-volume-name "${3:-$VOLUME_NAME}" -o "$2" "$1"
	}
	# sums_for <image> [sha]: the checksums file beside it, with a tarball line.
	sums_for() {
		local s="${2:-$(sha256_of "$1")}" out
		out="$(dirname "$1")/sums.txt"
		{
			printf '%s  %s\n' "$(printf '1%.0s' $(seq 64))" k3sm_x_darwin_arm64.tar.gz
			printf '%s  %s\n' "$s" "$(basename "$1")"
		} >"$out"
		printf '%s' "$out"
	}

	echo "the decisions"
	expect "name: a release name parses" 0 "^v1.2.3 release$" parse_image_name k3sm_1.2.3_darwin_arm64.dmg
	expect "name: a rehearsal name parses" 0 "^v1.2.3-rc.1 rehearsal$" parse_image_name k3sm_1.2.3-rc.1_darwin_arm64-unsigned.dmg
	local n
	for n in k3sm.dmg k3sm_v1.2.3_darwin_arm64.dmg k3sm_1.2_darwin_arm64.dmg k3sm_1.2.3_darwin_amd64.dmg \
		k3sm_01.2.3_darwin_arm64.dmg k3sm_1.2.3_darwin_arm64.dmg.dmg k3sm_1.2.3_darwin_arm64-signed.dmg; do
		expect "name: $n is refused" 1 "" parse_image_name "$n"
	done
	sigcase() { local kind; kind="$(printf '%b\n' "$2" | signature_kind)" || return 1; grep -qx -- "$1" <<<"$kind"; }
	expect "signature: ad-hoc" 0 "" sigcase adhoc 'Executable=x\nSignature=adhoc\nTeamIdentifier=not set'
	expect "signature: Developer ID with its team" 0 "" sigcase developer-id:ABCDE12345 \
		'Authority=Developer ID Application: Example (ABCDE12345)\nAuthority=Developer ID Certification Authority\nAuthority=Apple Root CA\nTeamIdentifier=ABCDE12345'
	expect "signature: Developer ID naming another team is other" 0 "" sigcase other \
		'Authority=Developer ID Application: Example (ZYXWV98765)\nTeamIdentifier=ABCDE12345'
	expect "signature: ad-hoc naming a team is other" 0 "" sigcase other 'Signature=adhoc\nTeamIdentifier=ABCDE12345'
	expect "signature: an Apple Development certificate is other" 0 "" sigcase other \
		'Authority=Apple Development: Example (ABCDE12345)\nTeamIdentifier=ABCDE12345'
	expect "signature: unsigned" 0 "" sigcase unsigned 'x: code object is not signed at all'

	# Every attach and detach of the cases below passes through here, so the
	# mount points can be checked afterwards and a lying attach or a busy volume
	# can be staged on the real image. attach-refused fails an attach without
	# making it. info-fixture, while it exists, is all hdiutil info prints: one
	# image on /dev/disk-fixture, which never reaches the real hdiutil; its
	# detach fails while fixture-stuck exists and otherwise ends the fixture.
	hdiutil() {
		local a m="" n
		case "$1" in
		attach)
			for a in "$@"; do
				[ "$m" != next ] || m="$a"
				[ "$a" != -mountpoint ] || m=next
			done
			printf '%s\n' "$m" >>"$T/mounts"
			[ ! -e "$T/attach-refused" ] || return 1
			command hdiutil "$@" || return $?
			[ ! -e "$T/attach-lies" ] || return 1
			;;
		info)
			if [ -f "$T/info-fixture" ]; then cat "$T/info-fixture"; else command hdiutil "$@"; fi
			;;
		detach)
			if [ "${!#}" = /dev/disk-fixture ]; then
				printf '%s\n' "${!#}" >>"$T/detached"
				[ ! -e "$T/fixture-stuck" ] || return 1
				rm -f "$T/info-fixture"
				return 0
			fi
			n="$(cat "$T/detach-busy" 2>/dev/null || echo 0)"
			if [ "$n" -gt 0 ]; then
				echo "$((n - 1))" >"$T/detach-busy"
				return 16
			fi
			command hdiutil "$@"
			;;
		*) command hdiutil "$@" ;;
		esac
	}
	# fixture_attached [dir]: an image from this self-test (or from under dir)
	# is still attached. Read the list whole: grep -q would end the pipe early,
	# and under pipefail hdiutil's SIGPIPE would read as "not found".
	fixture_attached() {
		local attached_now
		attached_now="$(hdiutil info)"
		grep -F "$(info_dir "${1:-$T}")" <<<"$attached_now" >"$T/out"
	}
	echo "the images (hdiutil, no network)"
	if [ -n "$given" ]; then
		[ -d "$given/Contents" ] || die "--self-test: not an app bundle: $given"
		app="$given"
	else
		fixture_app "$T/app" "$REHEARSAL_BUNDLE_ID" 1.2.3
		app="$T/app/k3sm.app"
	fi
	ver="$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
	tag="v$ver"
	local rname rel
	rname="$(image_name "$tag" | sed 's/\.dmg$/-unsigned.dmg/')"
	rel="$(image_name "$tag")"
	fixture_app "$T/relapp" "$BUNDLE_ID" "$ver"
	# The broken trees, each a copy of the good layout with one thing wrong.
	mktree() { mkdir -p "$T/src-$1"; ditto --norsrc --noqtn "${2:-$app}" "$T/src-$1/k3sm.app"; }
	mktree nolink
	mktree badlink; ln -s /tmp "$T/src-badlink/Applications"
	mktree extra; ln -s /Applications "$T/src-extra/Applications"; printf 'readme\n' >"$T/src-extra/README.txt"
	mktree volname; ln -s /Applications "$T/src-volname/Applications"
	mktree tampered; ln -s /Applications "$T/src-tampered/Applications"; printf 'x\n' >"$T/src-tampered/k3sm.app/Contents/Resources/added.txt"
	mktree release "$T/relapp/k3sm.app"; ln -s /Applications "$T/src-release/Applications"
	# One at a time: hdiutil create run side by side can leave an image attached.
	bash "$MAKE_DMG" "$app" "$T/good/$rname" >/dev/null || die "--self-test: make-dmg.sh failed"
	if ! { raw_image "$T/src-nolink" "$T/nolink/$rname" &&
		raw_image "$T/src-badlink" "$T/badlink/$rname" &&
		raw_image "$T/src-extra" "$T/extra/$rname" &&
		raw_image "$T/src-volname" "$T/volname/$rname" k3sm-x &&
		raw_image "$T/src-tampered" "$T/tampered/$rname" &&
		raw_image "$T/src-release" "$T/release/$rel"; }; then
		die "--self-test: hdiutil makehybrid could not build the fixture images"
	fi
	good="$T/good/$rname"

	expect "a good rehearsal image passes" 0 "^verify-release: ok $rname" verify_image "$good" "$(sums_for "$good")" ""
	expect "the CLI form --image --checksums passes it too" 0 "^verify-release: ok" \
		bash "$0" --image "$good" --checksums "$T/good/sums.txt"
	expect "a wrong checksum fails, before any mount" 1 "the image is not mounted" \
		verify_image "$good" "$(sums_for "$good" "$(printf '0%.0s' $(seq 64))")" ""
	printf '%s  %s\n' "$(sha256_of "$good")" other.dmg >"$T/good/sums.txt"
	expect "a checksums file with no line for the image fails" 1 "has no line for" verify_image "$good" "$T/good/sums.txt" ""
	printf '%s  %s\n%s  %s\n' "$(sha256_of "$good")" "$rname" "$(sha256_of "$good")" "$rname" >"$T/good/sums.txt"
	expect "two lines for the image fail" 1 "more than one line" verify_image "$good" "$T/good/sums.txt" ""
	printf '%s %s\n' "$(sha256_of "$good")" "$rname" >"$T/good/sums.txt"
	expect "a malformed checksums line fails" 1 "is not '<sha256>  <name>'" verify_image "$good" "$T/good/sums.txt" ""
	expect "a missing checksums file fails" 1 "no checksums file" verify_image "$good" "$T/none.txt" ""
	expect "a missing Applications link fails" 1 "not a symlink to /Applications" \
		verify_image "$T/nolink/$rname" "$(sums_for "$T/nolink/$rname")" ""
	expect "an Applications link to elsewhere fails" 1 "not a symlink to /Applications" \
		verify_image "$T/badlink/$rname" "$(sums_for "$T/badlink/$rname")" ""
	expect "an extra root entry fails" 1 "image root holds \[Applications, README.txt, k3sm.app\]" \
		verify_image "$T/extra/$rname" "$(sums_for "$T/extra/$rname")" ""
	expect "the wrong volume name fails" 1 "named 'k3sm-x', not 'k3sm'" \
		verify_image "$T/volname/$rname" "$(sums_for "$T/volname/$rname")" ""
	expect "an app modified after signing fails codesign --deep" 1 "codesign --verify --strict --deep rejects k3sm.app" \
		verify_image "$T/tampered/$rname" "$(sums_for "$T/tampered/$rname")" ""
	mkdir -p "$T/asrel" "$T/misnamed" "$T/notdmg"
	cp "$good" "$T/asrel/$(image_name "$tag")"
	expect "a rehearsal image under the release name fails: not Developer ID" 1 "not with a Developer ID" \
		verify_image "$T/asrel/$(image_name "$tag")" "$(sums_for "$T/asrel/$(image_name "$tag")")" ""
	cp "$good" "$T/misnamed/k3sm.dmg"
	expect "a misnamed image fails" 1 "is not named" verify_image "$T/misnamed/k3sm.dmg" "$(sums_for "$T/misnamed/k3sm.dmg")" ""
	printf 'not a disk image\n' >"$T/notdmg/$rname"
	expect "a file that is not a disk image fails" 1 "cannot attach the image" \
		verify_image "$T/notdmg/$rname" "$(sums_for "$T/notdmg/$rname")" ""
	expect "--team-id on a rehearsal image fails" 1 "is a rehearsal image with none" \
		verify_image "$good" "$(sums_for "$good")" ABCDE12345
	# attach-refused keeps a wrong mount point (the old /mnt) off the real hdiutil.
	local mounts_before
	mounts_before="$(wc -l <"$T/mounts" | tr -d ' ')"
	: >"$T/attach-refused"
	TMPDIR="$T/no-such-tmp" expect "a temp dir that cannot be created fails, named" 1 "cannot create a temp dir: " \
		verify_image "$good" "$(sums_for "$good")" ""
	rm -f "$T/attach-refused"
	if [ "$(wc -l <"$T/mounts" | tr -d ' ')" = "$mounts_before" ]; then
		ok "a temp dir that cannot be created fails before any attach"
	else
		bad "a temp dir that cannot be created fails before any attach"
	fi
	: >"$T/attach-lies"
	expect "an attach that fails after mounting reports it" 1 "cannot attach the image" verify_image "$good" "$(sums_for "$good")" ""
	rm -f "$T/attach-lies"
	if fixture_attached; then
		bad "an attach that fails after mounting leaves nothing attached"
		detach_fixture_images "$T"
	else
		ok "an attach that fails after mounting leaves nothing attached"
	fi
	echo 2 >"$T/detach-busy"
	expect "a volume busy at detach still passes, by a retry" 0 "^verify-release: ok" verify_image "$good" "$(sums_for "$good")" ""
	rm -f "$T/detach-busy"
	if fixture_attached; then
		bad "a volume busy at detach is left detached"
		detach_fixture_images "$T"
	else
		ok "a volume busy at detach is left detached"
	fi

	echo "the self-test's own cleanup (a stubbed hdiutil info; nothing is attached)"
	# fake_info <dir>: hdiutil info lists one image under <dir>, mounted under it.
	fake_info() {
		printf '%s\n' '================================================' "image-path      : $1/fixture.dmg" \
			"/dev/disk-fixture	Apple_HFS	$1/mnt" >"$T/info-fixture"
	}
	# tv and tp: this self-test's dir spelled through /var (or /tmp) and through
	# /private/var (or /private/tmp). hdiutil info can print either.
	local tv="" tp=""
	case "$T" in
	/private/var/* | /private/tmp/*) tp="$T" tv="${T#/private}" ;;
	/var/* | /tmp/*) tv="$T" tp="/private$T" ;;
	esac
	if [ -z "$tv" ]; then
		echo "  skip: $T is under neither /var nor /tmp, so it has one spelling"
	else
		fake_info "$tv"
		if fixture_attached "$tp"; then ok "fixture_attached finds a /private path in its /var spelling"; else bad "fixture_attached finds a /private path in its /var spelling"; fi
		fake_info "$tp"
		if fixture_attached "$tv"; then ok "fixture_attached finds a /var path in its /private/var spelling"; else bad "fixture_attached finds a /var path in its /private/var spelling"; fi
		: >"$T/detached"
		fake_info "$tv"
		detach_fixture_images "$tp" >"$T/out" 2>&1
		fake_info "$tp"
		detach_fixture_images "$tv" >>"$T/out" 2>&1
		if [ "$(grep -c -x /dev/disk-fixture "$T/detached")" = 2 ]; then
			ok "the fixture detach finds its image in either spelling"
		else
			bad "the fixture detach finds its image in either spelling"
		fi
	fi
	mkdir -p "$T/cleanup/mnt"
	printf 'x\n' >"$T/cleanup/mnt/file"
	fake_info "$T/cleanup"
	: >"$T/fixture-stuck"
	selftest_cleanup "$T/cleanup" >"$T/out" 2>&1 || true
	rm -f "$T/fixture-stuck"
	if [ -f "$T/cleanup/mnt/file" ] && grep -q "still attached" "$T/out"; then
		ok "the cleanup keeps a dir whose image will not detach, and names it"
	else
		bad "the cleanup keeps a dir whose image will not detach, and names it"
	fi
	: >"$T/detached"
	fake_info "$T/cleanup"
	selftest_cleanup "$T/cleanup" >"$T/out" 2>&1 || true
	if grep -qx /dev/disk-fixture "$T/detached" && [ ! -e "$T/cleanup" ]; then
		ok "the cleanup detaches first, then removes the dir"
	else
		bad "the cleanup detaches first, then removes the dir"
	fi
	rm -f "$T/info-fixture"

	echo "the bundle's files (no image)"
	expect "a bundle with no hard link passes the app checks" 0 "" app_problems "$app" "$tag" rehearsal ""
	fixture_app "$T/hardlink" "$REHEARSAL_BUNDLE_ID" "$ver"
	ln "$T/hardlink/k3sm.app/Contents/Resources/notes.txt" "$T/hardlink/k3sm.app/Contents/Resources/notes-link.txt"
	codesign --force --sign - --timestamp=none "$T/hardlink/k3sm.app" >/dev/null 2>&1
	expect "a signed bundle holding a hard link fails" 1 "holds a hard link (.*/Contents/Resources/notes" \
		app_problems "$T/hardlink/k3sm.app" "$tag" rehearsal ""
	if [ "$(id -u)" = 0 ]; then
		echo "  skip: the chmod 000 fixture is readable by root; the stub-find cases below cover the same branch"
	else
		fixture_app "$T/unreadable" "$REHEARSAL_BUNDLE_ID" "$ver"
		mkdir "$T/unreadable/k3sm.app/Contents/Resources/locked"
		chmod 000 "$T/unreadable/k3sm.app/Contents/Resources/locked"
		expect "a bundle with an unreadable directory fails the hard-link check" 1 "find could not check k3sm.app for hard links" \
			app_problems "$T/unreadable/k3sm.app" "$tag" rehearsal ""
		chmod 700 "$T/unreadable/k3sm.app/Contents/Resources/locked"
	fi
	mkdir -p "$T/findstub"
	cat >"$T/findstub/find" <<'STUB'
#!/usr/bin/env bash
echo "find: simulated warning" >&2
[ -z "${FAKE_FIND_RC:-}" ] || exit "$FAKE_FIND_RC"
exec /usr/bin/find "$@"
STUB
	chmod +x "$T/findstub/find"
	stubbed() { (PATH="$T/findstub:$PATH" "$@"); }
	expect "a find that warns on stderr but succeeds fails, not as a hard link" 1 "find could not check k3sm.app for hard links (exit 0)" \
		stubbed app_problems "$app" "$tag" rehearsal ""
	if grep -q "holds a hard link" "$T/out"; then bad "a stderr warning was reported as a hard link"; else ok "a stderr warning is not reported as a hard link"; fi
	FAKE_FIND_RC=3 expect "a find that warns and exits non-zero fails the hard-link check" 1 "find could not check k3sm.app for hard links (exit 3)" \
		stubbed app_problems "$app" "$tag" rehearsal ""

	echo "the Developer ID branch (fake codesign, spctl and stapler; real hdiutil)"
	local F="$T/fakes" relimg="$T/release/$rel" relsums
	mkdir -p "$F"
	relsums="$(sums_for "$relimg")"
	cat >"$F/codesign" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "codesign $*" >>"$FAKE_LOG"
if [ "$1" = -dv ]; then
	printf 'Executable=x\nAuthority=Developer ID Application: Example (%s)\nAuthority=Developer ID Certification Authority\nAuthority=Apple Root CA\nTeamIdentifier=%s\n' "${FAKE_TEAM:-ABCDE12345}" "${FAKE_TEAM:-ABCDE12345}" >&2
	exit 0
fi
exit "${FAKE_CODESIGN_RC:-0}"
EOF
	cat >"$F/spctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "spctl $*" >>"$FAKE_LOG"
exit "${FAKE_SPCTL_RC:-0}"
EOF
	cat >"$F/xcrun" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "xcrun $*" >>"$FAKE_LOG"
[ "$1 $2" = "stapler validate" ] || exit 97
exit "${FAKE_STAPLER_RC:-0}"
EOF
	chmod +x "$F/"*
	# The fixture executable holds no stamp; the pin check reads a fake one.
	cat >"$F/check-team-pin.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "check-team-pin $*" >>"$FAKE_LOG"
exit "${FAKE_PIN_RC:-0}"
EOF
	export FAKE_LOG="$T/fake.log"
	signed() { : >"$FAKE_LOG"; (PATH="$F:$PATH" CHECK_TEAM_PIN="$F/check-team-pin.sh" "$@"); }
	# with_env <NAME=value> <command...>: export it for this subshell's command.
	with_env() { export "${1?}"; shift; "$@"; }
	expect "a Developer ID image the tools accept passes" 0 "^verify-release: ok $rel" signed verify_image "$relimg" "$relsums" ""
	local req
	req="$(developer_id_requirement ABCDE12345)"
	if grep -qF -- "codesign --verify --strict -R=$req $relimg" "$FAKE_LOG" &&
		grep -qx -- "spctl -a -t open --context context:primary-signature $relimg" "$FAKE_LOG" &&
		grep -qx -- "xcrun stapler validate $relimg" "$FAKE_LOG" &&
		grep -qF -- "codesign --verify --strict --deep -R=$req " "$FAKE_LOG" &&
		grep -q -- "^xcrun stapler validate .*/k3sm.app$" "$FAKE_LOG" &&
		grep -q -- "^check-team-pin .*/k3sm.app/Contents/MacOS/k3sm-app ABCDE12345$" "$FAKE_LOG"; then
		ok "it checks the image and the app against the team's requirement, spctl, both staples and the pin"
	else
		cp "$FAKE_LOG" "$T/out"; bad "it checks the image and the app against the team's requirement, spctl, both staples and the pin"
	fi
	expect "--team-id naming the same team passes" 0 "^verify-release: ok" signed verify_image "$relimg" "$relsums" ABCDE12345
	expect "--team-id naming another team fails" 1 "not --team-id ZYXWV98765" signed verify_image "$relimg" "$relsums" ZYXWV98765
	expect "spctl rejecting the image fails" 1 "spctl -a -t open" signed with_env FAKE_SPCTL_RC=3 verify_image "$relimg" "$relsums" ""
	expect "stapler rejecting fails" 1 "stapler validate rejects" signed with_env FAKE_STAPLER_RC=65 verify_image "$relimg" "$relsums" ""
	expect "codesign rejecting fails" 1 "codesign --verify --strict rejects the image" signed with_env FAKE_CODESIGN_RC=1 verify_image "$relimg" "$relsums" ""
	expect "a wrong compiled pin fails" 1 "not pinned to exactly the Team ID" signed with_env FAKE_PIN_RC=1 verify_image "$relimg" "$relsums" ""
	expect "the release name with a rehearsal bundle id fails" 1 "CFBundleIdentifier is 'io.k3sm.app.rehearsal', not 'io.k3sm.app'" \
		signed verify_image "$T/asrel/$(image_name "$tag")" "$T/asrel/sums.txt" ""

	echo "the download (file:// fixtures; the CLI allows https only)"
	# The fake k3sm-verify-index: it logs its arguments and prints FAKE_VI_OUT,
	# or refuses as the real one does when FAKE_VI_RC is not 0.
	cat >"$F/k3sm-verify-index" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_VI_LOG"
if [ "${FAKE_VI_RC:-0}" != 0 ]; then echo "REFUSE: signature: the fake refuses" >&2; exit "$FAKE_VI_RC"; fi
cat "$FAKE_VI_OUT"
EOF
	chmod +x "$F/k3sm-verify-index"
	VERIFY_INDEX_TOOL="$F/k3sm-verify-index"
	export FAKE_VI_LOG="$T/fake-vi.log"
	# vi_out <dir> <tag>: what k3sm-verify-index prints for a good index of
	# <tag> served from <dir> (its image, its tarball line and its index).
	vi_out() {
		local s i
		s="$1/$(checksums_name "$2")" i="$1/$(image_name "$2")"
		printf 'tag: %s\nissuedAt: 2026-12-01T00:00:00Z\nsignedAt: 2026-12-01T00:00:05Z\nminimumSupportedTag: v0.3.0\n' "$2"
		printf 'image.name: %s\nimage.sha256: %s\nimage.size: %s\n' "$(basename "$i")" "$(sha256_of "$i")" "$(stat -f %z "$i")"
		printf 'archive.name: %s\narchive.sha256: %s\n' "$(archive_name "$2")" "$(sums_sha "$s" "$(archive_name "$2")")"
		printf 'payloadManifest.sha256: %s\np7m.sha256: %s\n' "$(printf 'e%.0s' $(seq 64))" "$(sha256_of "$1/$(index_name "$2")")"
	}
	# serve_index <dir> <tag> <vi-out>: add the tarball line, the index, its
	# alias and their two lines to a served release, and the verifier's output
	# for it to <vi-out>. A tag without an index ignores them.
	serve_index() {
		local sums
		sums="$1/$(checksums_name "$2")"
		printf 'fixture release index %s\n' "$2" >"$1/$(index_name "$2")"
		cp "$1/$(index_name "$2")" "$1/$INDEX_ALIAS"
		printf '%s  %s\n' "$(printf 'c%.0s' $(seq 64))" "$(archive_name "$2")" >>"$sums"
		(cd "$1" && shasum -a 256 "$(index_name "$2")" "$INDEX_ALIAS") >>"$sums"
		vi_out "$1" "$2" >"$3"
	}
	local S="$T/server"
	mkdir -p "$S/ok" "$S/none" "$S/badsum"
	cp "$relimg" "$S/ok/$rel"
	(cd "$S/ok" && shasum -a 256 "$rel" >"$(checksums_name "$tag")")
	(cd "$S/ok" && shasum -a 256 "$rel" >"$S/none/$(checksums_name "$tag")")
	serve_index "$S/ok" "$tag" "$S/ok.vi"
	cp "$relimg" "$S/badsum/$rel"
	printf '%s  %s\n' "$(printf 'f%.0s' $(seq 64))" "$rel" >"$S/badsum/$(checksums_name "$tag")"
	serve_index "$S/badsum" "$tag" "$S/badsum.vi"
	fetched() { (CURL_PROTO='=file' TMPDIR="$T/dl" "$@"); }
	env_tmpdir_case() { (TMPDIR="$T/dl/" mount_parent_problem "$T/dl/tmp.x"); }
	mkdir -p "$T/dl"
	# --team-id ABCDE12345, the fake codesign's team: a final of v0.3.0 or later
	# needs it for its index, and any other release passes with it too.
	expect "a release downloaded and verified passes" 0 "^verify-release: ok $rel" \
		signed fetched with_env FAKE_VI_OUT="$S/ok.vi" verify_tag "$tag" "file://$S/ok" ABCDE12345
	expect "a release without a disk image fails" 1 "cannot download .*$rel" fetched verify_tag "$tag" "file://$S/none" ABCDE12345
	expect "a release whose checksum does not match fails" 1 "the image is not mounted" fetched verify_tag "$tag" "file://$S/badsum" ABCDE12345
	expect "a release with no checksums file fails" 1 "cannot download .*checksums" fetched verify_tag "$tag" "file://$T/nowhere" ABCDE12345
	if [ -z "$(ls -A "$T/dl")" ]; then ok "every download directory is removed"; else ls -A "$T/dl" >"$T/out"; bad "every download directory is removed"; fi
	expect "the CLI refuses a tag that is not vX.Y.Z" 2 "not vMAJOR.MINOR.PATCH" bash "$0" 1.2.3
	expect "the CLI refuses a repo that is not owner/name" 2 "not owner/name" bash "$0" v1.2.3 --repo 'a/b;c'
	expect "the CLI refuses a malformed --team-id" 2 "not a 10-character Team ID" bash "$0" --image "$good" --checksums "$T/x" --team-id abc

	echo "the release index (fixture assets, the fake k3sm-verify-index; no network)"
	local I="$T/index" it=v0.3.1 iv ia ii
	iv="$(index_name "$it")"; ia="$INDEX_ALIAS"; ii="$(image_name "$it")"
	mkdir -p "$I/good"
	printf 'fixture image\n' >"$I/good/$ii"
	(cd "$I/good" && shasum -a 256 "$ii" >"$(checksums_name "$it")")
	serve_index "$I/good" "$it" "$I/good.vi"
	# icase <name>: a copy of the good assets to break one thing in.
	icase() { rm -rf "${I:?}/$1"; cp -R "$I/good" "$I/$1"; printf '%s' "$I/$1"; }
	# isums <dir> <name> <sha|-> : set (or, with -, drop) the checksums line for <name>.
	isums() {
		local f
		f="$1/$(checksums_name "$it")"
		awk -v n="$2" -v h="$3" 'substr($0, 67) == n { if (h != "-") print h "  " n; next } { print }' "$f" >"$f.new"
		mv "$f.new" "$f"
	}
	# ivi <name> <key> <value>: the good verifier output with one field changed.
	ivi() { awk -v k="$2: " -v v="$3" 'index($0, k) == 1 { print k v; next } { print }' "$I/good.vi" >"$I/$1.vi"; printf '%s' "$I/$1.vi"; }
	# ichk <dir> <vi-out> <pin> [NAME=value]: index_problems on <dir>, in a subshell.
	ichk() ( local dir="$1" out="$2" pin="$3"; shift 3; [ "$#" = 0 ] || export "${1?}"; export FAKE_VI_OUT="$out"; index_problems "$dir" "$it" "$pin" "$VERIFY_INDEX_TOOL" )
	local x z64 d64
	z64="$(printf '0%.0s' $(seq 64))"; d64="$(printf 'd%.0s' $(seq 64))"
	: >"$FAKE_VI_LOG"
	expect "index: good assets and a good verifier output pass" 0 "" ichk "$I/good" "$I/good.vi" ABCDE12345
	if grep -qx -- "$I/good/$iv --team-id ABCDE12345 --kind stable --expect-tag $it" "$FAKE_VI_LOG"; then
		ok "index: the verifier runs on the versioned index with --team-id, --kind stable and --expect-tag"
	else
		cp "$FAKE_VI_LOG" "$T/out"; bad "index: the verifier runs on the versioned index with --team-id, --kind stable and --expect-tag"
	fi
	expect "index: no --team-id fails, named" 1 "checking it needs --team-id" ichk "$I/good" "$I/good.vi" ""
	x="$(icase alias-byte)"; printf 'fixture release index %s\r' "$it" >"$x/$ia"
	expect "index: an alias differing by one byte fails" 1 "$ia is not byte-equal to $iv" ichk "$x" "$I/good.vi" ABCDE12345
	x="$(icase noline-v)"; isums "$x" "$iv" -
	expect "index: no checksums line for the versioned index fails" 1 "has 0 lines for $iv" ichk "$x" "$I/good.vi" ABCDE12345
	x="$(icase noline-a)"; isums "$x" "$ia" -
	expect "index: no checksums line for the alias fails" 1 "has 0 lines for $ia" ichk "$x" "$I/good.vi" ABCDE12345
	x="$(icase dupline-a)"; printf '%s  %s\n' "$(sums_sha "$x/$(checksums_name "$it")" "$ia")" "$ia" >>"$x/$(checksums_name "$it")"
	expect "index: two checksums lines for the alias fail" 1 "has 2 lines for $ia" ichk "$x" "$I/good.vi" ABCDE12345
	x="$(icase badline-v)"; isums "$x" "$iv" "$d64"
	expect "index: a wrong checksums line for the versioned index fails" 1 "the sha256 of $iv is .*, not $d64" ichk "$x" "$I/good.vi" ABCDE12345
	x="$(icase badline-a)"; isums "$x" "$ia" "$d64"
	expect "index: a wrong checksums line for the alias fails" 1 "the sha256 of $ia is .*, not $d64" ichk "$x" "$I/good.vi" ABCDE12345
	if grep -q "list different sha256" "$T/out"; then ok "index: lines for the two names that differ are named"; else bad "index: lines for the two names that differ are named"; fi
	expect "index: the verifier exiting non-zero fails, with its reason" 1 "k3sm-verify-index rejects $iv (exit 1)" ichk "$I/good" "$I/good.vi" ABCDE12345 FAKE_VI_RC=1
	if grep -q "REFUSE: signature: the fake refuses" "$T/out"; then ok "index: the verifier's refusal is shown"; else bad "index: the verifier's refusal is shown"; fi
	expect "index: a wrong image.name fails" 1 "image.name is 'k3sm_0.3.2_darwin_arm64.dmg', not '$ii'" \
		ichk "$I/good" "$(ivi name image.name k3sm_0.3.2_darwin_arm64.dmg)" ABCDE12345
	expect "index: a wrong image.sha256 fails" 1 "image.sha256 is '$z64'" ichk "$I/good" "$(ivi isha image.sha256 "$z64")" ABCDE12345
	expect "index: a wrong image.size fails" 1 "image.size is '1', not" ichk "$I/good" "$(ivi isize image.size 1)" ABCDE12345
	expect "index: a wrong archive.name fails" 1 "archive.name is 'k3sm_0.3.1_darwin_amd64.tar.gz'" \
		ichk "$I/good" "$(ivi aname archive.name k3sm_0.3.1_darwin_amd64.tar.gz)" ABCDE12345
	expect "index: a wrong archive.sha256 fails" 1 "archive.sha256 is '$z64'" ichk "$I/good" "$(ivi asha archive.sha256 "$z64")" ABCDE12345
	expect "index: a wrong p7m.sha256 fails" 1 "p7m.sha256 is '$z64'" ichk "$I/good" "$(ivi psha p7m.sha256 "$z64")" ABCDE12345
	grep -v '^image.size: ' "$I/good.vi" >"$I/nosize.vi"
	expect "index: verifier output with no image.size line fails" 1 "printed no single image.size line" ichk "$I/good" "$I/nosize.vi" ABCDE12345
	x="$(icase notar)"; isums "$x" "$(archive_name "$it")" -
	expect "index: a checksums file with no tarball line fails" 1 "has 0 lines for $(archive_name "$it")" ichk "$x" "$I/good.vi" ABCDE12345

	# Downloads: a missing asset fails before any mount; the rest mount real
	# fixture images (makehybrid) under the fake codesign, spctl and stapler.
	x="$(icase srv-noidx)"; rm "$x/$iv"
	expect "index: a release missing the versioned index fails" 1 "cannot download .*/$iv" fetched verify_tag "$it" "file://$x" ABCDE12345
	x="$(icase srv-noalias)"; rm "$x/$ia"
	expect "index: a release missing the alias fails" 1 "cannot download .*/$ia" fetched verify_tag "$it" "file://$x" ABCDE12345
	expect "index: a v0.3.x final without --team-id fails before any download" 1 "needs --team-id" fetched verify_tag "$it" "file://$T/nowhere" ""
	expect "index: the CLI refuses a v0.3.x final without --team-id, before any request" 1 "needs --team-id" bash "$0" "$it"
	expect "index: the CLI refuses a --verify-index-tool that is not executable" 2 "not an executable file" \
		bash "$0" "$it" --team-id ABCDE12345 --verify-index-tool "$T/no-such-tool"
	expect "index: the CLI refuses --verify-index-tool with --stable-url" 2 "" bash "$0" --stable-url --verify-index-tool "$VERIFY_INDEX_TOOL"
	fixture_app "$T/app031" "$BUNDLE_ID" 0.3.1
	fixture_app "$T/app025" "$BUNDLE_ID" 0.2.5
	mktree app031 "$T/app031/k3sm.app"; ln -s /Applications "$T/src-app031/Applications"
	mktree app025 "$T/app025/k3sm.app"; ln -s /Applications "$T/src-app025/Applications"
	local srv rct=v0.3.1-rc.1 oldt=v0.2.5
	for srv in final vibad rc old; do mkdir -p "$I/srv-$srv"; done
	if ! { raw_image "$T/src-app031" "$I/srv-final/$ii" &&
		raw_image "$T/src-app031" "$I/srv-rc/$(image_name "$rct")" &&
		raw_image "$T/src-app025" "$I/srv-old/$(image_name "$oldt")"; }; then
		die "--self-test: hdiutil makehybrid could not build the index fixture images"
	fi
	cp "$I/srv-final/$ii" "$I/srv-vibad/$ii"
	for srv in final vibad; do
		(cd "$I/srv-$srv" && shasum -a 256 "$ii" >"$(checksums_name "$it")")
		serve_index "$I/srv-$srv" "$it" "$I/srv-$srv.vi"
	done
	(cd "$I/srv-rc" && shasum -a 256 "$(image_name "$rct")" >"$(checksums_name "$rct")")
	(cd "$I/srv-old" && shasum -a 256 "$(image_name "$oldt")" >"$(checksums_name "$oldt")")
	: >"$FAKE_VI_LOG"
	expect "index: a v0.3.x final with a good index passes, downloaded" 0 "^verify-release: ok $iv and $ia sha256" \
		signed fetched with_env FAKE_VI_OUT="$I/srv-final.vi" verify_tag "$it" "file://$I/srv-final" ABCDE12345
	if grep -q -- "/$iv --team-id ABCDE12345 --kind stable --expect-tag $it$" "$FAKE_VI_LOG"; then
		ok "index: the downloaded index is the one verified"
	else
		cp "$FAKE_VI_LOG" "$T/out"; bad "index: the downloaded index is the one verified"
	fi
	expect "index: a v0.3.x final whose index the verifier refuses fails, downloaded" 1 "FAIL the release index of $it" \
		signed fetched with_env FAKE_VI_RC=1 verify_tag "$it" "file://$I/srv-vibad" ABCDE12345
	: >"$FAKE_VI_LOG"
	expect "index: a release candidate passes with no index and no --team-id" 0 "^verify-release: ok $(image_name "$rct")" \
		signed fetched verify_tag "$rct" "file://$I/srv-rc" ""
	expect "index: a v0.2.x final passes with no index and no --team-id" 0 "^verify-release: ok $(image_name "$oldt")" \
		signed fetched verify_tag "$oldt" "file://$I/srv-old" ""
	if [ ! -s "$FAKE_VI_LOG" ]; then ok "index: neither makes a verifier call"; else cp "$FAKE_VI_LOG" "$T/out"; bad "index: neither makes a verifier call"; fi
	if [ -z "$(ls -A "$T/dl")" ]; then ok "index: every download directory is removed"; else ls -A "$T/dl" >"$T/out"; bad "index: every download directory is removed"; fi

	echo "the stable link (JSON and header fixtures; no request is made)"
	local V="$T/stable" st="v1.2.3" sh1 sh2 sh3 vn sn cn an
	mkdir -p "$V"
	vn="$(image_name "$st")"; sn="$STABLE_NAME"; cn="$(checksums_name "$st")"; an="$INDEX_ALIAS"
	sh1="$(printf 'a%.0s' $(seq 64))"; sh2="$(printf 'b%.0s' $(seq 64))"; sh3="$(printf 'c%.0s' $(seq 64))"
	# rel_json <file> <tag> <assets...>: each asset is name:digest.
	rel_json() {
		local f="$1" t="$2" a first=1
		shift 2
		{ printf '{"tag_name":"%s","assets":[' "$t"
			for a in "$@"; do
				[ "$first" = 1 ] || printf ','
				first=0
				printf '{"name":"%s","digest":"sha256:%s"}' "${a%%:*}" "${a#*:}"
			done
			printf ']}\n'; } >"$f"
	}
	good_loc="https://github.com/$DEFAULT_REPO/releases/download/$st/$sn"
	good_iloc="https://github.com/$DEFAULT_REPO/releases/download/$st/$an"
	# sp: stable_problems with the good index alias redirect as <index-location>.
	sp() { stable_problems "$@" "$good_iloc"; }
	rel_json "$V/good.json" "$st" "$vn:$sh1" "$sn:$sh1" "$cn:$sh2" "$an:$sh3"
	printf '%s  %s\n%s  %s\n%s  %s\n' "$sh1" "$vn" "$sh1" "$sn" "$sh3" "$an" >"$V/good.txt"
	expect "a good latest release passes" 0 "" sp "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" "$good_loc"
	expect "a path-only Location passes" 0 "" sp "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" "/$DEFAULT_REPO/releases/download/$st/$sn"
	expect "a CRLF Location passes" 0 "" sp "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" "$good_loc"$'\r'
	rel_json "$V/nostable.json" "$st" "$vn:$sh1" "$cn:$sh2" "$an:$sh3"
	expect "a release missing the stable name fails" 1 "has no asset $sn" sp "$DEFAULT_REPO" "$V/nostable.json" "$V/good.txt" "$good_loc"
	rel_json "$V/noversioned.json" "$st" "$sn:$sh1" "$cn:$sh2" "$an:$sh3"
	expect "a release missing the versioned name fails" 1 "has no asset $vn" sp "$DEFAULT_REPO" "$V/noversioned.json" "$V/good.txt" "$good_loc"
	printf '%s  %s\n%s  %s\n%s  %s\n' "$sh1" "$vn" "$sh2" "$sn" "$sh3" "$an" >"$V/differ.txt"
	expect "two different sha256 lines fail" 1 "list different sha256" sp "$DEFAULT_REPO" "$V/good.json" "$V/differ.txt" "$good_loc"
	printf '%s  %s\n%s  %s\n' "$sh1" "$vn" "$sh3" "$an" >"$V/oneline.txt"
	expect "a checksums file with no stable line fails" 1 "has 0 lines for $sn" sp "$DEFAULT_REPO" "$V/good.json" "$V/oneline.txt" "$good_loc"
	printf '%s  %s\n%s  %s\n%s  %s\n%s  %s\n' "$sh1" "$vn" "$sh1" "$sn" "$sh1" "$sn" "$sh3" "$an" >"$V/dup.txt"
	expect "two stable lines fail" 1 "has 2 lines for $sn" sp "$DEFAULT_REPO" "$V/good.json" "$V/dup.txt" "$good_loc"
	rel_json "$V/baddigest.json" "$st" "$vn:$sh1" "$sn:$sh2" "$cn:$sh2" "$an:$sh3"
	expect "an asset digest that differs from the checksums fails" 1 "digest for $sn" sp "$DEFAULT_REPO" "$V/baddigest.json" "$V/good.txt" "$good_loc"
	expect "a redirect to the wrong tag fails" 1 "redirects to" sp "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" "https://github.com/$DEFAULT_REPO/releases/download/v1.2.2/$sn"
	expect "no redirect at all fails" 1 "redirects to ''" sp "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" ""
	printf 'not json\n' >"$V/bad.json"
	expect "release JSON that does not parse fails" 1 "does not parse" sp "$DEFAULT_REPO" "$V/bad.json" "$V/good.txt" "$good_loc"
	rel_json "$V/noalias.json" "$st" "$vn:$sh1" "$sn:$sh1" "$cn:$sh2"
	expect "a v0.3.0-or-later latest release missing the index alias fails" 1 "has no asset $an" sp "$DEFAULT_REPO" "$V/noalias.json" "$V/good.txt" "$good_loc"
	rel_json "$V/badalias.json" "$st" "$vn:$sh1" "$sn:$sh1" "$cn:$sh2" "$an:$sh2"
	expect "an index alias digest that differs from the checksums fails" 1 "digest for $an is '$sh2', not $sh3" sp "$DEFAULT_REPO" "$V/badalias.json" "$V/good.txt" "$good_loc"
	printf '%s  %s\n%s  %s\n' "$sh1" "$vn" "$sh1" "$sn" >"$V/noaliasline.txt"
	expect "a checksums file with no index alias line fails" 1 "has 0 lines for $an" sp "$DEFAULT_REPO" "$V/good.json" "$V/noaliasline.txt" "$good_loc"
	expect "an index alias redirect to the wrong tag fails" 1 "latest/download/$an redirects to" stable_problems "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" "$good_loc" \
		"https://github.com/$DEFAULT_REPO/releases/download/v1.2.2/$an"
	expect "an index alias redirect to the image fails" 1 "latest/download/$an redirects to" stable_problems "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" "$good_loc" "$good_loc"
	expect "no index alias redirect fails" 1 "latest/download/$an redirects to ''" stable_problems "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" "$good_loc"
	expect "a path-only index alias Location passes" 0 "" stable_problems "$DEFAULT_REPO" "$V/good.json" "$V/good.txt" "$good_loc" "/$DEFAULT_REPO/releases/download/$st/$an"
	local ot=v0.2.9 ovn
	ovn="$(image_name "$ot")"
	rel_json "$V/old.json" "$ot" "$ovn:$sh1" "$sn:$sh1" "$(checksums_name "$ot"):$sh2"
	printf '%s  %s\n%s  %s\n' "$sh1" "$ovn" "$sh1" "$sn" >"$V/old.txt"
	expect "a v0.2.x latest release passes with no index alias and no index redirect" 0 "" stable_problems "$DEFAULT_REPO" "$V/old.json" "$V/old.txt" \
		"https://github.com/$DEFAULT_REPO/releases/download/$ot/$sn"
	expect "the CLI refuses --stable-url with a tag" 2 "" bash "$0" --stable-url v1.2.3

	echo "the mount points"
	local systemp
	systemp="$(getconf DARWIN_USER_TEMP_DIR)"
	expect "a mount point directly in the system temp folder fails the shape check" 1 "directly under a temp root" mount_parent_problem "${systemp}tmp.x"
	expect "the same under its /private path" 1 "directly under a temp root" mount_parent_problem "/private${systemp}tmp.x"
	expect "a mount point directly in TMPDIR fails the shape check" 1 "directly under a temp root" env_tmpdir_case
	expect "a mount point in a work dir passes the shape check" 0 "" mount_parent_problem "${systemp}work.x/mnt"
	local m mounts=0 shape=0 left=0
	: >"$T/out"
	while IFS= read -r m; do
		mounts=$((mounts + 1))
		mount_parent_problem "$m" >>"$T/out" || shape=$((shape + 1))
		if [ -e "$(dirname "$m")" ]; then
			echo "$m: its work dir is still there" >>"$T/out"
			left=$((left + 1))
		fi
	done <"$T/mounts"
	if [ "$mounts" -gt 0 ] && [ "$shape" = 0 ]; then ok "no real mount point ($mounts) is a direct child of a temp root"; else echo "$mounts mounts" >>"$T/out"; bad "no real mount point is a direct child of a temp root"; fi
	if [ "$mounts" -gt 0 ] && [ "$left" = 0 ]; then ok "every mount point and work dir is removed"; else bad "every mount point and work dir is removed"; fi
	if grep -qF "$T/dl/" "$T/mounts"; then ok "the mount point follows TMPDIR"; else cp "$T/mounts" "$T/out"; bad "the mount point follows TMPDIR"; fi

	if fixture_attached; then
		bad "no fixture image is left attached"
	else
		ok "no fixture image is left attached"
	fi
	echo "verify-release self-test: $passes passed, $fails failed"
	[ "$fails" -eq 0 ] || { echo "verify-release self-test: FAILED"; return 1; }
	echo "verify-release self-test: all passed"
}

# ---- main -------------------------------------------------------------------------
main() {
	local tag="" repo="$DEFAULT_REPO" image="" sums="" pin="" stable=0 vitool=""
	case "${1:-}" in
	--self-test)
		[ "$#" -le 2 ] || usage
		self_test "${2:-}"
		return
		;;
	"" | -h | --help) usage ;;
	esac
	while [ "$#" -gt 0 ]; do
		case "$1" in
		--repo) repo="${2:?--repo needs a value}"; shift 2 ;;
		--team-id) pin="${2:?--team-id needs a value}"; shift 2 ;;
		--stable-url) stable=1; shift ;;
		--image) image="${2:?--image needs a value}"; shift 2 ;;
		--checksums) sums="${2:?--checksums needs a value}"; shift 2 ;;
		--verify-index-tool) vitool="${2:?--verify-index-tool needs a value}"; shift 2 ;;
		-*) echo "verify-release: unknown argument: $1" >&2; usage ;;
		*) [ -z "$tag" ] || usage; tag="$1"; shift ;;
		esac
	done
	[ -z "$pin" ] || [[ "$pin" =~ ^[A-Z0-9]{10}$ ]] || { echo "verify-release: --team-id '$pin' is not a 10-character Team ID" >&2; exit 2; }
	if [ "$stable" = 1 ]; then
		[ -z "$tag" ] && [ -z "$image" ] && [ -z "$sums" ] && [ -z "$pin" ] && [ -z "$vitool" ] || usage
		[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "verify-release: --repo '$repo' is not owner/name" >&2; exit 2; }
		verify_stable "$repo"
		return
	fi
	if [ -n "$image" ] || [ -n "$sums" ]; then
		[ -z "$tag" ] && [ -n "$image" ] && [ -n "$sums" ] && [ -z "$vitool" ] || usage
		verify_image "$image" "$sums" "$pin"
		return
	fi
	valid_version "$tag" || { echo "verify-release: '$tag' is not vMAJOR.MINOR.PATCH[-rc.N]" >&2; exit 2; }
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "verify-release: --repo '$repo' is not owner/name" >&2; exit 2; }
	if [ -n "$vitool" ]; then
		[ -f "$vitool" ] && [ -x "$vitool" ] || { echo "verify-release: --verify-index-tool '$vitool' is not an executable file" >&2; exit 2; }
		VERIFY_INDEX_TOOL="$vitool"
	fi
	verify_tag "$tag" "https://github.com/$repo/releases/download/$tag" "$pin"
}
main "$@"
