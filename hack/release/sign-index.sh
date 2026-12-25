#!/usr/bin/env bash
# Copyright The k3sm Authors.
# SPDX-License-Identifier: Apache-2.0
#
# sign-index.sh --in <index.json> --out <dir>/k3sm_<version>_release-index.p7m
#               --identity "Developer ID Application: <name> (<TEAMID>)"
#               --team-id <TEAMID>
#
# The release index signing step, run by a person at the build Mac (release.sh
# step 8 calls it; its step 9 runs k3sm-verify-index on the result, which this
# script does not):
#
#   1. check the arguments: --in a regular file; --out not existing, named
#      exactly k3sm_<version>_release-index.p7m, in a directory that is not a
#      symbolic link, owned by the user, mode 0700 and holding no stale
#      .sign-index.* temporary; --team-id ten capitals or digits; --identity
#      "Developer ID Application: ... (<team-id>)"
#   2. confirm the intent: the app checkout this script sits in must be a git
#      checkout whose hack/release and hack/release-index-cms are clean
#      (git status --porcelain prints nothing for them). --in is read once,
#      into a private work directory, and that copy must be 1 to 65536 bytes
#      (ReleaseIndex.maxBytes); every later step uses the copy. The two Swift
#      sources are copied there too and compiled from the copies (tools mode
#      0500). It prints the sha256 of the copy of --in, of sign-index.sh,
#      sign-index.swift and der.swift, the checkout's HEAD commit and the
#      identity, then reads one line from /dev/tty and goes on only when it
#      is exactly y
#   3. sign: the compiled sign-index.swift sign finds exactly one keychain
#      identity (default search list) whose certificate common name equals
#      --identity, requires its certificate to be within its validity period,
#      to carry the Developer ID Application marker 1.2.840.113635.100.6.1.13
#      and to have the subject OU --team-id, and writes
#      CMS SignedData through CMSEncoder: one signer, the content attached,
#      SHA-256, and the certificate chain with its root (leaf, Developer ID
#      intermediate, Apple root; kCMSCertificateChainWithRootOrFail). The
#      verifier evaluates the chain against Apple's roots from the system
#      anchor store, so the root copy in the message is not what it trusts; it
#      is included so the message carries the whole three-certificate chain
#      the verifier requires, as the test fixtures it accepts do, and a signer
#      whose root cannot be found fails here rather than at the verifier
#   4. timestamp, the path make-kind-fixtures.sh proved: der.swift signature
#      extracts the signer's signature value; /usr/bin/openssl ts -query
#      -sha256 -cert hashes it; curl posts the query (only that hash, no
#      credential) to http://timestamp.apple.com/ts01, which offers no https,
#      with bounded timeouts and one retry (curl -q, so no .curlrc); the reply's PKIStatus must be
#      granted (0 or 1) and the token's message imprint must be SHA-256 of
#      exactly the signature sent; der.swift add-token splices the token into
#      the signer as the unsigned attribute id-aa-timeStampToken
#   5. check the result: at most 262144 bytes (ReleaseIndexVerifier's cap);
#      SignedData whose digest algorithms are SHA-256 only, with attached id-data
#      content, exactly three certificates, exactly one signer with a SHA-256
#      digest and exactly one timestamp token; /usr/bin/security cms -D
#      extracts content byte-identical to the copy of --in
#   6. write it: a temporary file in the --out directory, mode 0644, then a
#      hard link to the --out name (which fails rather than replace a file
#      that appeared meanwhile) and the temporary name removed. The last line
#      says the file is not yet verified: k3sm-verify-index does that
#
# The compile and curl steps run under env -i with only PATH, HOME, TMPDIR (the
# work directory) and DEVELOPER_DIR when set; the keychain signer keeps the
# person's environment, which it needs to reach the login keychain.
#
# Any failure, and EXIT, INT, TERM or HUP, leaves no --out file, no temporary
# and no work directory. It never reads, prints or stores a secret:
# the identity is named, and the system may ask the person at the Mac to allow
# the key's use.
#
# It refuses to run unattended, as release.sh does: when CLAUDECODE or
# K3SM_AUTO is set at all, when stdin is not a terminal, or when /dev/tty
# cannot be opened, naming every reason that applies.
#
# hack/release/sign-index.sh --self-test
#
# runs every step but the keychain signer and the network with fakes: a
# throwaway openssl chain signs (keys in a temporary directory, removed on
# exit), a local openssl ts -reply with a throwaway authority answers, a
# throwaway git checkout holds copies of the three files, and a file stands in
# for /dev/tty. It drives check-cert with throwaway certificates. It needs no
# keychain, no network and no terminal.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CMS_DIR="$(cd "$HERE/../release-index-cms" && pwd)"

# The signing policy. Fixed here, never read from the environment; the
# self-test alone replaces SIGNER, CURL, the two compiled tools, REPO_DIR
# (the checkout whose files are checked and hashed) and TTY_IN.
REPO_DIR="$(cd "$HERE/../.." && pwd -P)"
TTY_IN=/dev/tty
SAFE_PATH=/usr/bin:/bin:/usr/sbin:/sbin
SIGNER=keychain_sign
CURL=/usr/bin/curl
OPENSSL=/usr/bin/openssl
TSA_URL=http://timestamp.apple.com/ts01
DER_BIN=""
CMS_BIN=""
MAX_IN=65536
MAX_OUT=262144
SHA256_OID=2.16.840.1.101.3.4.2.1
# What cleanup removes; set by sign_index.
WORK_DIR=""
TMP_FILE=""

die() { echo "sign-index: $*" >&2; exit 1; }
refuse() {
	printf '%s\n' "$1" | sed 's/^/sign-index: REFUSE: /' >&2
	shift
	[ "$#" -eq 0 ] || printf 'sign-index: %s\n' "$@" >&2
	exit 3
}

# attended_problems <claudecode-set> <k3sm-auto-set> <stdin-tty> <dev-tty>:
# each argument 1 or 0. Prints one line per reason the signer must not run;
# prints nothing when it may.
attended_problems() {
	[ "$1" = 0 ] || echo "automation-env: CLAUDECODE is set (an agent session)"
	[ "$2" = 0 ] || echo "automation-env: K3SM_AUTO is set (an automated session)"
	[ "$3" = 1 ] || echo "no-tty: stdin is not a terminal"
	[ "$4" = 1 ] || echo "no-tty: /dev/tty cannot be opened"
}

check_attended() {
	local cc=0 auto=0 stdin=0 tty=0 problems
	[ -z "${CLAUDECODE+x}" ] || cc=1
	[ -z "${K3SM_AUTO+x}" ] || auto=1
	[ ! -t 0 ] || stdin=1
	if (exec 3<>/dev/tty) 2>/dev/null; then tty=1; fi
	problems="$(attended_problems "$cc" "$auto" "$stdin" "$tty")"
	[ -z "$problems" ] || refuse "$problems" \
		"Signing the release index uses the maintainer's Developer ID identity; run it yourself in a terminal."
}

# cleanup: remove the temporary --out name and the work directory. Paths come
# from the globals, never from the trap string.
cleanup() {
	[ -z "$TMP_FILE" ] || rm -f -- "$TMP_FILE"
	[ -z "$WORK_DIR" ] || rm -rf -- "$WORK_DIR"
	TMP_FILE="" WORK_DIR=""
}
on_signal() { cleanup; trap - EXIT; exit "$1"; }
install_cleanup() {
	trap cleanup EXIT
	trap 'on_signal 129' HUP
	trap 'on_signal 130' INT
	trap 'on_signal 143' TERM
}

# scrubbed <tmpdir> <command...>: run with an empty environment but a fixed
# PATH, HOME, TMPDIR=<tmpdir> and, when set, DEVELOPER_DIR (xcrun's choice of
# toolchain).
scrubbed() {
	local tmpdir="$1"
	shift
	/usr/bin/env -i PATH="$SAFE_PATH" HOME="$HOME" TMPDIR="$tmpdir/" \
		${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} "$@"
}

# git_repo <args...>: git in REPO_DIR, scrubbed, without the system or global
# configuration and with no fsmonitor program.
git_repo() {
	/usr/bin/env -i PATH="$SAFE_PATH" HOME="$HOME" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
		/usr/bin/git -c core.fsmonitor=false -C "$REPO_DIR" "$@"
}

# build_tools <src-dir> <dir>: compile <src-dir>/der.swift and
# <src-dir>/sign-index.swift into <dir>, scrubbed, the tools mode 0500.
build_tools() {
	mkdir -p "$2/module-cache"
	if ! scrubbed "$2" /usr/bin/xcrun swiftc -O -module-cache-path "$2/module-cache" "$1/der.swift" -o "$2/der" >"$2/swiftc.log" 2>&1 ||
		! scrubbed "$2" /usr/bin/xcrun swiftc -O -module-cache-path "$2/module-cache" "$1/sign-index.swift" -o "$2/cms" >>"$2/swiftc.log" 2>&1; then
		sed 's/^/    /' "$2/swiftc.log" >&2
		return 1
	fi
	chmod 0500 "$2/der" "$2/cms"
	DER_BIN="$2/der" CMS_BIN="$2/cms"
}

# keychain_sign <identity> <team-id> <in> <out>: the real signer. It keeps the
# person's environment: the Security framework reaches the login keychain and
# its Allow prompt through the user's login session.
keychain_sign() { "$CMS_BIN" sign "$1" "$2" "$3" "$4"; }

# tsa_post <query> <reply>: one bounded request, no .curlrc, no redirects,
# http only, scrubbed.
tsa_post() {
	scrubbed "$WORK_DIR" "$CURL" -q -fsS --proto =http --max-redirs 0 --connect-timeout 10 --max-time 30 --max-filesize 65536 \
		-H 'Content-Type: application/timestamp-query' --data-binary "@$1" -o "$2" "$TSA_URL"
}

sha256_of() { /usr/bin/shasum -a 256 "$1" | cut -d' ' -f1; }

# confirm: read one line from TTY_IN; true only for exactly y.
confirm() {
	local answer=""
	printf 'sign-index: sign exactly these bytes with this identity? Type y and press Return: ' >&2
	IFS= read -r answer <"$TTY_IN" || true
	[ "$answer" = y ]
}

# inspect_problems <p7m> <in>: prints one line per failed check of step 5.
inspect_problems() {
	local p7m="$1" in="$2" facts size want line
	size="$(/usr/bin/stat -f %z "$p7m")"
	[ "$size" -le "$MAX_OUT" ] || echo "    $size bytes, over the $MAX_OUT byte cap"
	facts="$("$CMS_BIN" inspect "$p7m" 2>&1)" || { echo "    not CMS SignedData: $facts"; return; }
	for want in "digest-algorithms=$SHA256_OID" "econtent-type=1.2.840.113549.1.7.1" "econtent=attached" \
		"signers=1" "signer.0.digest=$SHA256_OID" "signer.0.timestamp-tokens=1" "certificates=3"; do
		grep -qxF -- "$want" <<<"$facts" && continue
		line="$(grep -F -- "${want%%=*}=" <<<"$facts" | head -n 1 || true)"
		echo "    want $want, have ${line:-nothing}"
	done
	if ! /usr/bin/security cms -D -i "$p7m" -o "$p7m.content" >"$p7m.cms-log" 2>&1; then
		echo "    security cms -D cannot decode it"
	elif ! /usr/bin/cmp -s "$p7m.content" "$in"; then
		echo "    the embedded content is not byte-identical to the copy of --in"
	fi
}

# sign_index <args...>: steps 1 to 6 of the header.
sign_index() {
	local in="" out="" identity="" team="" size tool dir name hash attempt status imprint problems stale top dirty head_commit copy
	while [ "$#" -gt 0 ]; do
		[ "$#" -ge 2 ] || die "usage: sign-index.sh --in <json> --out <p7m> --identity <name> --team-id <TEAMID>"
		case "$1" in
		--in) [ -z "$in" ] || die "--in given twice"; in="$2" ;;
		--out) [ -z "$out" ] || die "--out given twice"; out="$2" ;;
		--identity) [ -z "$identity" ] || die "--identity given twice"; identity="$2" ;;
		--team-id) [ -z "$team" ] || die "--team-id given twice"; team="$2" ;;
		*) die "unknown argument: $1" ;;
		esac
		shift 2
	done
	[ -n "$in" ] && [ -n "$out" ] && [ -n "$identity" ] && [ -n "$team" ] ||
		die "usage: sign-index.sh --in <json> --out <p7m> --identity <name> --team-id <TEAMID>"

	[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || die "not a Team ID: $team"
	[[ "$identity" == "Developer ID Application: "?*" ($team)" ]] ||
		die "the identity is not \"Developer ID Application: ... ($team)\": $identity"
	[ -f "$in" ] && [ ! -L "$in" ] || die "--in is not a regular file: $in"
	[ ! -e "$out" ] && [ ! -L "$out" ] || die "--out already exists: $out"
	name="$(basename "$out")"
	[[ "$name" =~ ^k3sm_(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-rc\.(0|[1-9][0-9]{0,3}))?_release-index\.p7m$ ]] ||
		die "--out is not named k3sm_<version>_release-index.p7m: $name"
	dir="$(dirname "$out")"
	[ -d "$dir" ] && [ ! -L "$dir" ] || die "the --out directory is not a directory: $dir"
	[ "$(/usr/bin/stat -f %u "$dir")" = "$(id -u)" ] && [ "$(/usr/bin/stat -f %Lp "$dir")" = 700 ] ||
		die "the --out directory is not private to this user (owner $(id -u), mode 0700): $dir"
	for stale in "$dir"/.sign-index.*; do
		[ -e "$stale" ] || [ -L "$stale" ] || continue
		die "a stale temporary from an earlier run is in the --out directory; check and remove it: $stale"
	done
	for tool in "$OPENSSL" /usr/bin/security /usr/bin/xcrun /usr/bin/shasum /usr/bin/git /usr/bin/env; do
		[ -x "$tool" ] || die "missing tool: $tool"
	done

	top="$(git_repo rev-parse --show-toplevel 2>/dev/null)" && [ -n "$top" ] && [ "$(cd "$top" 2>/dev/null && pwd -P)" = "$REPO_DIR" ] ||
		refuse "not-a-checkout: $REPO_DIR is not the top of a git checkout" \
			"Sign from a clone of the app repository, so the signer's sources are a known commit."
	dirty="$(git_repo status --porcelain -- hack/release hack/release-index-cms 2>&1)" ||
		refuse "not-a-checkout: git status fails in $REPO_DIR" "$dirty"
	[ -z "$dirty" ] || refuse "dirty-tree: hack/release or hack/release-index-cms differs from HEAD in $REPO_DIR" \
		"    ${dirty//$'\n'/$'\n'    }" "Commit or remove the changes, then run it again."
	head_commit="$(git_repo rev-parse --verify 'HEAD^{commit}' 2>/dev/null)" || refuse "not-a-checkout: $REPO_DIR has no HEAD commit"

	install_cleanup
	WORK_DIR="$(mktemp -d)"
	copy="$WORK_DIR/index.json"
	/usr/bin/head -c "$((MAX_IN + 1))" -- "$in" >"$copy" 2>/dev/null || die "--in is not readable: $in"
	size="$(/usr/bin/stat -f %z "$copy")"
	[ "$size" -ge 1 ] && [ "$size" -le "$MAX_IN" ] || die "--in is not 1 to $MAX_IN bytes: $in"
	mkdir -m 700 "$WORK_DIR/src"
	cat -- "$REPO_DIR/hack/release-index-cms/der.swift" >"$WORK_DIR/src/der.swift"
	cat -- "$REPO_DIR/hack/release-index-cms/sign-index.swift" >"$WORK_DIR/src/sign-index.swift"
	if [ -z "$CMS_BIN" ]; then
		echo "==> compile the CMS tools"
		build_tools "$WORK_DIR/src" "$WORK_DIR" || die "could not compile hack/release-index-cms; nothing was signed"
	fi

	echo "==> about to sign, with the Developer ID identity, exactly:"
	echo "    input             $(sha256_of "$copy")  ($size bytes read once from $in)"
	echo "    sign-index.sh     $(sha256_of "$REPO_DIR/hack/release/sign-index.sh")"
	echo "    sign-index.swift  $(sha256_of "$WORK_DIR/src/sign-index.swift")"
	echo "    der.swift         $(sha256_of "$WORK_DIR/src/der.swift")"
	echo "    checkout          $REPO_DIR at $head_commit"
	echo "    identity          $identity"
	confirm || refuse "not-confirmed: the answer was not exactly y; nothing was signed"

	echo "==> sign the copy of $(basename "$in") as \"$identity\""
	"$SIGNER" "$identity" "$team" "$copy" "$WORK_DIR/signed.p7m" || die "the signer failed; nothing was written"
	[ -s "$WORK_DIR/signed.p7m" ] || die "the signer wrote nothing; nothing was written"

	echo "==> timestamp the signature ($TSA_URL)"
	"$DER_BIN" signature "$WORK_DIR/signed.p7m" "$WORK_DIR/signature.bin" || die "no signature value in the signer's output"
	hash="$(/usr/bin/shasum -a 256 "$WORK_DIR/signature.bin" | cut -d' ' -f1)"
	"$OPENSSL" ts -query -data "$WORK_DIR/signature.bin" -sha256 -cert -out "$WORK_DIR/query.tsq" 2>"$WORK_DIR/ts.log" ||
		die "openssl ts -query failed"
	for attempt in 1 2; do
		rm -f "$WORK_DIR/reply.tsr"
		tsa_post "$WORK_DIR/query.tsq" "$WORK_DIR/reply.tsr" && break
		[ "$attempt" = 1 ] || die "the timestamp request failed twice; nothing was written"
		echo "    the timestamp request failed; retrying once" >&2
	done
	status="$("$CMS_BIN" reply-status "$WORK_DIR/reply.tsr" 2>&1)" || die "the timestamp reply is unreadable: $status"
	case "$status" in 0 | 1) ;; *) die "the timestamp authority refused the request (PKIStatus $status); nothing was written" ;; esac
	"$OPENSSL" ts -reply -in "$WORK_DIR/reply.tsr" -token_out -out "$WORK_DIR/token.der" 2>"$WORK_DIR/ts.log" ||
		die "the timestamp reply holds no token"
	imprint="$("$CMS_BIN" imprint "$WORK_DIR/token.der" 2>&1)" || die "the timestamp token is unreadable: $imprint"
	[ "$imprint" = "$SHA256_OID $hash" ] ||
		die "the timestamp token's imprint is '$imprint', not SHA-256 $hash of the signature sent; nothing was written"
	"$DER_BIN" add-token "$WORK_DIR/signed.p7m" "$WORK_DIR/token.der" "$WORK_DIR/stamped.p7m" || die "could not add the token"

	echo "==> check the signed index"
	problems="$(inspect_problems "$WORK_DIR/stamped.p7m" "$copy")"
	[ -z "$problems" ] || { printf '%s\n' "$problems" >&2; die "the signed index fails its checks; nothing was written"; }

	echo "==> write $out"
	TMP_FILE="$(mktemp "$dir/.sign-index.XXXXXX")" || die "cannot create a temporary file in $dir"
	cat "$WORK_DIR/stamped.p7m" >"$TMP_FILE"
	chmod 0644 "$TMP_FILE"
	/bin/ln "$TMP_FILE" "$out" 2>/dev/null || die "--out appeared while signing; nothing was replaced: $out"
	rm -f "$TMP_FILE"
	TMP_FILE=""
	/usr/bin/cmp -s "$out" "$WORK_DIR/stamped.p7m" || { rm -f "$out"; die "the written file differs from the checked one"; }
	echo "    $(/usr/bin/shasum -a 256 "$out")"
	echo "sign-index: $out is signed but NOT yet verified; run k3sm-verify-index on it (release.sh step 9 does)"
}

SELF_T=""
self_cleanup() {
	[ -z "$SELF_T" ] || { chmod -R u+rwx "$SELF_T" 2>/dev/null; rm -rf -- "$SELF_T"; }
	SELF_T=""
}

# The helpers inside are called through check and SIGNER; the checks eval
# single-quoted conditions at check time.
# shellcheck disable=SC2016,SC2329
self_test() {
	local T pass=0 fail=0 dir in out id team rc log
	T="$(mktemp -d)"
	SELF_T="$T"
	trap self_cleanup EXIT
	trap 'self_cleanup; trap - EXIT; exit 130' INT
	trap 'self_cleanup; trap - EXIT; exit 143' TERM
	trap 'self_cleanup; trap - EXIT; exit 129' HUP
	log=""
	check() {
		local name="$1"; shift
		if "$@"; then echo "ok   $name"; pass=$((pass + 1)); return; fi
		echo "FAIL $name"
		fail=$((fail + 1))
		[ -z "$log" ] || printf '%s\n' "$log" | sed 's/^/    | /'
	}
	has_line() { grep -qxF -- "$2" <<<"$1"; }
	has_text() { grep -qF -- "$2" <<<"$1"; }
	empty_config() { printf '[req]\ndistinguished_name=dn\n[dn]\n'; }

	echo "==> compile the CMS tools"
	mkdir -m 700 "$T/tools"
	export SIGN_INDEX_CANARY=leaked
	build_tools "$CMS_DIR" "$T/tools" || { echo "FAIL compile"; return 1; }
	check "the compiled tools are mode 0500" eval \
		'[ "$(/usr/bin/stat -f %Lp "$T/tools/der")" = 500 ] && [ "$(/usr/bin/stat -f %Lp "$T/tools/cms")" = 500 ]'

	# A throwaway chain shaped like a Developer ID one, as make-kind-fixtures.sh makes.
	team=ABCDE12345
	id="Developer ID Application: k3sm TEST ONLY ($team)"
	mkdir -m 700 "$T/keys"
	"$OPENSSL" req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 30 \
		-subj "/CN=k3sm TEST ONLY Root CA/O=k3sm Test/C=US" -keyout "$T/keys/root.key" -out "$T/keys/root.pem" \
		-extensions v3 -config <(empty_config; printf '[v3]\nbasicConstraints = critical, CA:true\nkeyUsage = critical, keyCertSign, cRLSign\nsubjectKeyIdentifier = hash\n') 2>/dev/null
	issue() {
		printf '%s\nauthorityKeyIdentifier = keyid\nsubjectKeyIdentifier = hash\n' "$4" >"$T/keys/$1.ext"
		"$OPENSSL" req -new -newkey rsa:2048 -nodes -sha256 -subj "$3" -keyout "$T/keys/$1.key" -out "$T/keys/$1.csr" \
			-config <(empty_config) 2>/dev/null
		"$OPENSSL" x509 -req -sha256 -days 30 -in "$T/keys/$1.csr" -CA "$T/keys/$2.pem" -CAkey "$T/keys/$2.key" \
			-set_serial "0x$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')" -extfile "$T/keys/$1.ext" -out "$T/keys/$1.pem" 2>/dev/null
	}
	issue intermediate root "/CN=k3sm TEST ONLY Developer ID CA/O=k3sm Test/C=US" \
		'basicConstraints = critical, CA:true, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
1.2.840.113635.100.6.2.6 = ASN1:NULL'
	issue leaf intermediate "/CN=$id/OU=$team/O=k3sm Test/C=US" \
		'basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
1.2.840.113635.100.6.1.13 = ASN1:NULL'
	issue leaf2 intermediate "/CN=$id 2/OU=$team/O=k3sm Test/C=US" \
		'basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning'
	issue wrong-ou intermediate "/CN=$id/OU=ZZZZZ99999/O=k3sm Test/C=US" \
		'basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
1.2.840.113635.100.6.1.13 = ASN1:NULL'
	cat "$T/keys/intermediate.pem" "$T/keys/root.pem" >"$T/keys/chain.pem"
	# The throwaway timestamp authority.
	"$OPENSSL" req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 30 \
		-subj "/CN=k3sm TEST ONLY TSA/O=k3sm Test/C=US" -keyout "$T/keys/tsa.key" -out "$T/keys/tsa.pem" \
		-extensions v3 -config <(empty_config; printf '[v3]\nbasicConstraints = critical, CA:false\nkeyUsage = critical, digitalSignature\nextendedKeyUsage = critical, timeStamping\n') 2>/dev/null
	echo 01 >"$T/keys/tsaserial"
	tsa_config() {
		printf '[tsa]\ndefault_tsa = tsa1\n[tsa1]\nserial = %s\nsigner_cert = %s\nsigner_key = %s\n' \
			"$T/keys/tsaserial" "$T/keys/tsa.pem" "$T/keys/tsa.key"
		printf 'default_policy = 1.2.3.4.1\ndigests = %s\naccuracy = secs:1\nordering = no\ntsa_name = no\ness_cert_id_chain = no\n' "$1"
	}
	tsa_config sha256 >"$T/keys/tsa.cnf"
	tsa_config sha1 >"$T/keys/tsa-sha1.cnf"
	printf 'not the signature\n' >"$T/other.bin"
	"$OPENSSL" ts -query -data "$T/other.bin" -sha256 -cert -out "$T/other.tsq" 2>/dev/null

	# The Developer ID checks of sign-index.swift, on one certificate.
	local der now cc
	now="$(date +%s)"
	for der in leaf leaf2 wrong-ou; do
		"$OPENSSL" x509 -in "$T/keys/$der.pem" -outform DER -out "$T/keys/$der.der"
	done
	cert_check() { rc=0; log="$("$CMS_BIN" check-cert "$T/keys/$1.der" "$2" ${3:+"$3"} 2>&1)" || rc=$?; }
	cert_check leaf "$team"
	check "check-cert: a valid Developer-ID-shaped leaf passes (now)" eval '[ "$rc" = 0 ] && [ "$log" = "ok: \"$id\"" ]'
	cert_check leaf "$team" "$((now + 3600))"
	check "check-cert: a valid leaf passes at a given time" eval '[ "$rc" = 0 ]'
	cert_check leaf "$team" "$((now + 60 * 86400))"
	check "check-cert: an expired certificate fails the validity check" eval \
		'[ "$rc" != 0 ] && has_text "$log" "validity: the certificate has expired" && ! has_text "$log" "marker:" && ! has_text "$log" "team:"'
	cert_check leaf "$team" "$((now - 86400))"
	check "check-cert: a not-yet-valid certificate fails the validity check" eval \
		'[ "$rc" != 0 ] && has_text "$log" "validity: the certificate is not yet valid" && ! has_text "$log" "marker:"'
	cert_check leaf2 "$team"
	check "check-cert: a certificate without the marker fails the marker check" eval \
		'[ "$rc" != 0 ] && has_text "$log" "marker: the certificate lacks the Developer ID Application extension 1.2.840.113635.100.6.1.13" && ! has_text "$log" "validity:" && ! has_text "$log" "team:"'
	cert_check wrong-ou "$team"
	check "check-cert: a certificate with another OU fails the team check, printing no OU" eval \
		'[ "$rc" != 0 ] && has_text "$log" "team: the certificate'"'"'s subject OU is not exactly the Team ID $team" && ! has_text "$log" ZZZZZ99999 && ! has_text "$log" "marker:"'
	cert_check leaf ZZZZZ99999
	check "check-cert: the right certificate against another Team ID fails the team check" eval \
		'[ "$rc" != 0 ] && has_text "$log" "team:"'
	cc="$("$CMS_BIN" check-cert "$T/keys/leaf.der" "$team" "$((now + 60 * 86400))" 2>&1 || true)"
	check "check-cert: a refusal prints the common name and no other certificate data" eval \
		'has_text "$cc" "\"$id\"" && ! has_text "$cc" "k3sm Test" && ! has_text "$cc" "OU=" && ! has_text "$cc" "Developer ID CA"'

	# fake_sign <identity> <team-id> <in> <out>: FAKE_SIGN picks ok, fail, sha1,
	# two, other or swap (rewrite --in, as if it changed after the copy, then
	# sign what it was given).
	fake_sign() {
		local md=sha256 data="$3" extra=()
		echo called >"$T/signer-called"
		printf '%s\n' "$3" >"$T/signer-input"
		/usr/bin/stat -f %Lp "$(dirname "$3")" >"$T/signer-input-dir-mode"
		case "$FAKE_SIGN" in
		fail) return 1 ;;
		sha1) md=sha1 ;;
		two) extra=(-signer "$T/keys/leaf2.pem" -inkey "$T/keys/leaf2.key") ;;
		other) data="$T/other.bin" ;;
		swap) printf '{"schema":"k3sm.release-index/v1","tag":"v6.6.6"}\n' >"$in" ;;
		esac
		# -stream writes indefinite lengths, as CMSEncoder may; normalize must undo them.
		"$OPENSSL" cms -sign -binary -nodetach -stream -md "$md" -outform DER -signer "$T/keys/leaf.pem" \
			-inkey "$T/keys/leaf.key" ${extra[@]+"${extra[@]}"} -certfile "$T/keys/chain.pem" -in "$data" -out "$4.ber" 2>/dev/null
		echo "$1" >"$T/signer-identity"
		echo "$2" >"$T/signer-team"
		"$CMS_BIN" normalize "$4.ber" "$4"
	}
	# The fake curl is an executable, so it runs under the scrubbed
	# environment as the real one does. $T/fake-tsa picks ok, flaky,
	# http-fail, rejected or imprint; it records its arguments and environment.
	mkdir -m 700 "$T/bin"
	printf '#!/bin/bash\nT=%q OPENSSL=%q TSA_URL=%q\n' "$T" "$OPENSSL" "$TSA_URL" >"$T/bin/curl"
	cat >>"$T/bin/curl" <<'FAKE_CURL'
q="" o="" url=""
printf '%s\n' "$*" >>"$T/curl-calls"
/usr/bin/env >"$T/curl-env"
while [ "$#" -gt 0 ]; do
	case "$1" in
	--data-binary) q="${2#@}"; shift ;;
	-o) o="$2"; shift ;;
	http*) url="$1" ;;
	esac
	shift
done
[ "$url" = "$TSA_URL" ] || exit 2
case "$(cat "$T/fake-tsa")" in
http-fail) exit 22 ;;
flaky) [ -e "$T/flaked" ] || { : >"$T/flaked"; exit 28; } ;;
rejected) exec "$OPENSSL" ts -reply -config "$T/keys/tsa-sha1.cnf" -queryfile "$q" -out "$o" 2>/dev/null ;;
imprint) q="$T/other.tsq" ;;
esac
exec "$OPENSSL" ts -reply -config "$T/keys/tsa.cnf" -queryfile "$q" -out "$o" 2>/dev/null
FAKE_CURL
	chmod 0700 "$T/bin/curl"
	CURL="$T/bin/curl"

	# A throwaway checkout holding copies of the three files; the tty is a file.
	local git_quiet=(/usr/bin/env -i PATH="$SAFE_PATH" HOME="$T" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null /usr/bin/git -C "$T/repo")
	mkdir -p "$T/repo/hack/release" "$T/repo/hack/release-index-cms"
	cp "$HERE/sign-index.sh" "$T/repo/hack/release/"
	cp "$CMS_DIR/sign-index.swift" "$CMS_DIR/der.swift" "$T/repo/hack/release-index-cms/"
	"${git_quiet[@]}" init -q
	"${git_quiet[@]}" add hack
	"${git_quiet[@]}" -c user.name=test -c user.email=test@invalid -c commit.gpgsign=false commit -q -m fixture
	REPO_DIR="$(cd "$T/repo" && pwd -P)"
	TTY_IN="$T/answer"

	in="$T/k3sm_1.2.3_release-index.json"
	printf '{"schema":"k3sm.release-index/v1","tag":"v1.2.3"}\n' >"$in"
	# run_case <name> <sign-mode> <tsa-mode> [sign_index args]: a fresh private
	# output directory $T/<name>, the answer y unless ANSWER names another, the
	# result in rc and log.
	run_case() {
		local name="$1" sm="$2" tm="$3"
		shift 3
		dir="$T/$name"
		mkdir -m 700 "$dir"
		out="$dir/k3sm_1.2.3_release-index.p7m"
		rm -f "$T/curl-calls" "$T/curl-env" "$T/flaked" "$T/signer-called" "$T/signer-input"
		printf '%s\n' "$tm" >"$T/fake-tsa"
		printf '%s\n' "${ANSWER-y}" >"$TTY_IN"
		rc=0
		log="$(SIGNER=fake_sign FAKE_SIGN="$sm" sign_index "$@" 2>&1)" || rc=$?
	}
	not_signed() { [ ! -e "$T/signer-called" ]; }
	# empty_dir: the case's directory holds nothing (no output, no temporary).
	empty_dir() { [ -z "$(ls -A "$dir")" ]; }
	refused() { [ "$rc" != 0 ] && has_text "$log" "$1" && empty_dir; }

	# The happy path.
	run_case ok ok ok --in "$in" --out "$T/ok/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "happy path: exit 0" [ "$rc" = 0 ]
	check "happy path: exactly one file, the --out name" [ "$(ls -A "$dir")" = k3sm_1.2.3_release-index.p7m ]
	check "happy path: mode 0644" [ "$(/usr/bin/stat -f %Lp "$out" 2>/dev/null)" = 644 ]
	check "happy path: the signer got the identity and the Team ID" eval \
		'[ "$(cat "$T/signer-identity" 2>/dev/null)" = "$id" ] && [ "$(cat "$T/signer-team" 2>/dev/null)" = "$team" ]'
	check "happy path: the signer got the work-directory copy of --in, in a 0700 directory" eval \
		'[ "$(cat "$T/signer-input")" != "$in" ] && [ "$(basename "$(cat "$T/signer-input")")" = index.json ] && [ "$(cat "$T/signer-input-dir-mode")" = 700 ] && [ ! -e "$(cat "$T/signer-input")" ]'
	check "happy path: the printed digests are the real sha256 of --in and the three files" eval \
		'has_line "$log" "    input             $(sha256_of "$in")  ($(/usr/bin/stat -f %z "$in") bytes read once from $in)" && has_line "$log" "    sign-index.sh     $(sha256_of "$HERE/sign-index.sh")" && has_line "$log" "    sign-index.swift  $(sha256_of "$CMS_DIR/sign-index.swift")" && has_line "$log" "    der.swift         $(sha256_of "$CMS_DIR/der.swift")"'
	check "happy path: it prints the checkout, its HEAD commit and the identity" eval \
		'has_line "$log" "    checkout          $REPO_DIR at $("${git_quiet[@]}" rev-parse HEAD)" && has_line "$log" "    identity          $id"'
	check "happy path: the intent is printed before the signer runs" eval \
		'[ "$(grep -n "about to sign" <<<"$log" | cut -d: -f1)" -lt "$(grep -n "==> sign the copy" <<<"$log" | cut -d: -f1)" ]'
	check "happy path: the last line says the file is not yet verified, after the sha256 line" eval \
		'[ "$(tail -n 1 <<<"$log")" = "sign-index: $out is signed but NOT yet verified; run k3sm-verify-index on it (release.sh step 9 does)" ] && [ "$(tail -n 2 <<<"$log" | head -n 1)" = "    $(/usr/bin/shasum -a 256 "$out")" ]'
	check "happy path: curl runs with -q first, http only, no redirects and a size cap" eval \
		'[ "$(cut -d" " -f1 "$T/curl-calls")" = -q ] && has_text "$(cat "$T/curl-calls")" "--proto =http" && has_text "$(cat "$T/curl-calls")" "--max-redirs 0" && has_text "$(cat "$T/curl-calls")" "--max-filesize 65536"'
	check "happy path: curl runs in a scrubbed environment" eval \
		'! grep -q SIGN_INDEX_CANARY "$T/curl-env" && grep -qxF "PATH=$SAFE_PATH" "$T/curl-env"'
	check "happy path: no work directory or temporary is left" eval \
		'[ ! -e "$(dirname "$(cat "$T/signer-input")")" ] && [ -z "$(ls -A "$dir" | grep -v "^k3sm_1.2.3_release-index.p7m\$" || true)" ]'

	/usr/bin/security cms -D -i "$out" -o "$T/extracted" >/dev/null 2>&1 || true
	check "happy path: security cms -D extracts content byte-identical to --in" /usr/bin/cmp -s "$T/extracted" "$in"
	local facts
	facts="$("$CMS_BIN" inspect "$out" 2>&1 || true)"
	check "happy path: one signer, SHA-256, one token, three certificates, attached" eval \
		'has_line "$facts" signers=1 && has_line "$facts" "signer.0.digest=$SHA256_OID" && has_line "$facts" "digest-algorithms=$SHA256_OID" && has_line "$facts" signer.0.timestamp-tokens=1 && has_line "$facts" certificates=3 && has_line "$facts" econtent=attached'
	check "happy path: definite lengths only (der.swift reads it)" "$DER_BIN" signature "$out" "$T/sig-check"
	check "happy path: one request to $TSA_URL with the query content type" eval \
		'[ "$(wc -l <"$T/curl-calls" | tr -d " ")" = 1 ] && has_text "$(cat "$T/curl-calls")" "Content-Type: application/timestamp-query" && has_text "$(cat "$T/curl-calls")" "--max-time 30"'

	run_case flaky ok flaky --in "$in" --out "$T/flaky/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "one failed request is retried once and succeeds" eval '[ "$rc" = 0 ] && [ -f "$out" ] && [ "$(wc -l <"$T/curl-calls" | tr -d " ")" = 2 ]'

	# The intent: a clean checkout, the answer exactly y, one read of --in.
	cp "$in" "$T/swap.json"
	cp "$in" "$T/swap-original.json"
	in="$T/swap.json"
	run_case swap swap ok --in "$in" --out "$T/swap/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	/usr/bin/security cms -D -i "$out" -o "$T/swap-extracted" >/dev/null 2>&1 || true
	check "an --in swapped after the copy does not change what is signed" eval \
		'[ "$rc" = 0 ] && ! /usr/bin/cmp -s "$in" "$T/swap-original.json" && /usr/bin/cmp -s "$T/swap-extracted" "$T/swap-original.json"'
	in="$T/k3sm_1.2.3_release-index.json"

	local answer n=0
	for answer in n Y yes " y" "y " ""; do
		n=$((n + 1))
		ANSWER="$answer" run_case "answer-$n" ok ok --in "$in" --out "$T/answer-$n/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
		check "the answer '$answer' refuses before any signer call" eval \
			'[ "$rc" = 3 ] && has_text "$log" "REFUSE: not-confirmed" && not_signed && empty_dir && has_text "$log" "about to sign"'
	done
	: >"$T/answer-eof"
	rc=0; dir="$T/answer-eof-dir"; mkdir -m 700 "$dir"; rm -f "$T/signer-called"
	log="$(TTY_IN="$T/answer-eof" SIGNER=fake_sign FAKE_SIGN=ok sign_index --in "$in" --out "$dir/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team" 2>&1)" || rc=$?
	check "no answer at all (end of input) refuses before any signer call" eval '[ "$rc" = 3 ] && has_text "$log" "not-confirmed" && not_signed && empty_dir'

	printf '// changed\n' >>"$T/repo/hack/release-index-cms/der.swift"
	run_case dirty ok ok --in "$in" --out "$T/dirty/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "a modified file in hack/release-index-cms refuses before any signer call or prompt" eval \
		'[ "$rc" = 3 ] && has_text "$log" "REFUSE: dirty-tree" && has_text "$log" "hack/release-index-cms/der.swift" && not_signed && ! has_text "$log" "about to sign" && empty_dir'
	"${git_quiet[@]}" checkout -q -- hack
	printf 'x\n' >"$T/repo/hack/release/untracked.sh"
	run_case untracked ok ok --in "$in" --out "$T/untracked/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "an untracked file in hack/release refuses before any signer call" eval \
		'[ "$rc" = 3 ] && has_text "$log" "REFUSE: dirty-tree" && not_signed && empty_dir'
	rm -f "$T/repo/hack/release/untracked.sh"
	mkdir -p "$T/not-git"
	rc=0; dir="$T/not-git-out"; mkdir -m 700 "$dir"; rm -f "$T/signer-called"
	log="$(REPO_DIR="$(cd "$T/not-git" && pwd -P)" SIGNER=fake_sign FAKE_SIGN=ok sign_index --in "$in" --out "$dir/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team" 2>&1)" || rc=$?
	check "a directory that is not a git checkout refuses before any signer call" eval \
		'[ "$rc" = 3 ] && has_text "$log" "REFUSE: not-a-checkout" && not_signed && empty_dir'

	mkdir -m 700 "$T/stale"
	: >"$T/stale/.sign-index.AbC123"
	rc=0; dir="$T/stale"; rm -f "$T/signer-called"
	log="$(SIGNER=fake_sign FAKE_SIGN=ok sign_index --in "$in" --out "$dir/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team" 2>&1)" || rc=$?
	check "a stale .sign-index.* temporary in the --out directory refuses, naming it" eval \
		'[ "$rc" != 0 ] && has_text "$log" "stale temporary" && has_text "$log" "$T/stale/.sign-index.AbC123" && not_signed && [ "$(ls -A "$dir")" = .sign-index.AbC123 ]'

	# The argument refusals.
	run_case missing-in ok ok --in "$T/no-such.json" --out "$T/missing-in/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses a missing --in" refused "--in is not a regular file"
	cp "$in" "$T/unreadable.json"
	chmod 000 "$T/unreadable.json"
	run_case unreadable-in ok ok --in "$T/unreadable.json" --out "$T/unreadable-in/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses an unreadable --in" refused "--in is not readable"
	head -c 65537 /dev/zero >"$T/big.json"
	run_case big-in ok ok --in "$T/big.json" --out "$T/big-in/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses an --in over 65536 bytes (checked on the copy) before any signer call" eval \
		'refused "--in is not 1 to 65536 bytes" && not_signed'
	: >"$T/empty.json"
	run_case empty-in ok ok --in "$T/empty.json" --out "$T/empty-in/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses an empty --in" eval 'refused "--in is not 1 to 65536 bytes" && not_signed'
	mkdir -m 700 "$T/exists"
	printf 'old\n' >"$T/exists/k3sm_1.2.3_release-index.p7m"
	rc=0; log="$(SIGNER=fake_sign FAKE_SIGN=ok sign_index --in "$in" \
		--out "$T/exists/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team" 2>&1)" || rc=$?
	check "refuses an existing --out and leaves it unchanged" eval \
		'[ "$rc" != 0 ] && has_text "$log" "--out already exists" && [ "$(cat "$T/exists/k3sm_1.2.3_release-index.p7m")" = old ] && [ "$(ls -A "$T/exists" | wc -l | tr -d " ")" = 1 ]'
	run_case badname ok ok --in "$in" --out "$T/badname/release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses a wrongly named --out" refused "--out is not named k3sm_<version>_release-index.p7m"
	run_case badname-v ok ok --in "$in" --out "$T/badname-v/k3sm_v1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses a --out name with a v-prefixed version" refused "--out is not named"
	mkdir -m 755 "$T/open"
	dir="$T/open"
	rc=0; log="$(SIGNER=fake_sign FAKE_SIGN=ok sign_index --in "$in" \
		--out "$T/open/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team" 2>&1)" || rc=$?
	check "refuses a --out directory that is not private (0755)" refused "is not private to this user"
	run_case wrongteam ok ok --in "$in" --out "$T/wrongteam/k3sm_1.2.3_release-index.p7m" \
		--identity "Developer ID Application: k3sm TEST ONLY (ZZZZZ99999)" --team-id "$team"
	check "refuses an identity that does not end in (<team-id>)" refused "the identity is not"
	run_case noteam ok ok --in "$in" --out "$T/noteam/k3sm_1.2.3_release-index.p7m" --identity "k3sm TEST ONLY" --team-id "$team"
	check "refuses an identity with no (<team-id>) at all" refused "the identity is not"
	run_case badteam ok ok --in "$in" --out "$T/badteam/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id abcde12345
	check "refuses a malformed --team-id" refused "not a Team ID"

	# Signer and timestamp failures leave no output.
	run_case signer-fail fail ok --in "$in" --out "$T/signer-fail/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "a signer failure leaves no output" refused "the signer failed"
	run_case tsa-http ok http-fail --in "$in" --out "$T/tsa-http/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "a TSA http failure (twice) leaves no output" eval \
		'[ "$rc" != 0 ] && has_text "$log" "the timestamp request failed twice" && empty_dir && [ "$(wc -l <"$T/curl-calls" | tr -d " ")" = 2 ]'
	run_case tsa-rejected ok rejected --in "$in" --out "$T/tsa-rejected/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "a TSA reply with a rejected status leaves no output" refused "refused the request (PKIStatus 2)"
	run_case tsa-imprint ok imprint --in "$in" --out "$T/tsa-imprint/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "a token whose imprint is not the hash sent leaves no output" refused "the timestamp token's imprint is"

	# Results that fail the checks are refused and nothing stays behind.
	run_case sha1 sha1 ok --in "$in" --out "$T/sha1/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "a SHA-1 result is refused and removed" eval \
		'refused "want signer.0.digest=$SHA256_OID, have signer.0.digest=1.3.14.3.2.26"'
	run_case two two ok --in "$in" --out "$T/two/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "a result with two signers is refused and removed" refused "want signers=1, have signers=2"
	run_case other other ok --in "$in" --out "$T/other/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "a result whose content differs from --in is refused and removed" refused "not byte-identical to the copy of --in"

	# The attended refusal, as a child process with stdin not a terminal.
	child() { env "$@" bash "$HERE/sign-index.sh" --in "$in" --out "$T/child/k3sm_1.2.3_release-index.p7m" \
		--identity "$id" --team-id "$team" </dev/null 2>&1; }
	mkdir -m 700 "$T/child"
	dir="$T/child"
	rc=0; log="$(child -u K3SM_AUTO CLAUDECODE=1)" || rc=$?
	check "refuses under CLAUDECODE" eval '[ "$rc" = 3 ] && has_line "$log" "sign-index: REFUSE: automation-env: CLAUDECODE is set (an agent session)" && empty_dir'
	rc=0; log="$(child -u CLAUDECODE K3SM_AUTO=1)" || rc=$?
	check "refuses under K3SM_AUTO" eval '[ "$rc" = 3 ] && has_line "$log" "sign-index: REFUSE: automation-env: K3SM_AUTO is set (an automated session)" && empty_dir'
	rc=0; log="$(child -u CLAUDECODE -u K3SM_AUTO)" || rc=$?
	check "refuses without a tty" eval '[ "$rc" = 3 ] && has_line "$log" "sign-index: REFUSE: no-tty: stdin is not a terminal" && ! has_text "$log" automation-env && empty_dir'
	check "the attended refusal prints no step" eval '! has_text "$log" "==>"'

	echo "sign-index self-test: $pass passed, $fail failed"
	[ "$fail" = 0 ]
}

if [ "${1:-}" = "--self-test" ] && [ "$#" -eq 1 ]; then
	self_test
	exit
fi

check_attended
sign_index "$@"
