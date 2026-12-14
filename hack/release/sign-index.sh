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
#   1. check the arguments: --in a readable regular file of 1 to 65536 bytes
#      (ReleaseIndex.maxBytes); --out not existing, named exactly
#      k3sm_<version>_release-index.p7m, in a directory that is not a symbolic
#      link, owned by the user and mode 0700; --team-id ten capitals or
#      digits; --identity "Developer ID Application: ... (<team-id>)"
#   2. sign: hack/release-index-cms/sign-index.swift sign, compiled into a
#      private work directory, finds exactly one keychain identity (default
#      search list) whose certificate common name equals --identity and writes
#      CMS SignedData through CMSEncoder: one signer, the content attached,
#      SHA-256, and the certificate chain with its root (leaf, Developer ID
#      intermediate, Apple root; kCMSCertificateChainWithRootOrFail). The
#      verifier evaluates the chain against Apple's roots from the system
#      anchor store, so the root copy in the message is not what it trusts; it
#      is included so the message carries the whole three-certificate chain
#      the verifier requires, as the test fixtures it accepts do, and a signer
#      whose root cannot be found fails here rather than at the verifier
#   3. timestamp, the path make-kind-fixtures.sh proved: der.swift signature
#      extracts the signer's signature value; /usr/bin/openssl ts -query
#      -sha256 -cert hashes it; curl posts the query (only that hash, no
#      credential) to http://timestamp.apple.com/ts01, which offers no https,
#      with bounded timeouts and one retry; the reply's PKIStatus must be
#      granted (0 or 1) and the token's message imprint must be SHA-256 of
#      exactly the signature sent; der.swift add-token splices the token into
#      the signer as the unsigned attribute id-aa-timeStampToken
#   4. check the result: at most 262144 bytes (ReleaseIndexVerifier's cap);
#      SignedData whose digest algorithms are SHA-256 only, with attached id-data
#      content, exactly three certificates, exactly one signer with a SHA-256
#      digest and exactly one timestamp token; /usr/bin/security cms -D
#      extracts content byte-identical to --in
#   5. write it: a temporary file in the --out directory, mode 0644, then a
#      hard link to the --out name (which fails rather than replace a file
#      that appeared meanwhile) and the temporary name removed
#
# Any failure leaves no --out file. It never reads, prints or stores a secret:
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
# exit) and a local openssl ts -reply with a throwaway authority answers. It
# needs no keychain, no network and no terminal.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CMS_DIR="$(cd "$HERE/../release-index-cms" && pwd)"

# The signing policy. Fixed here, never read from the environment; the
# self-test alone replaces SIGNER, CURL and the two compiled tools.
SIGNER=keychain_sign
CURL=/usr/bin/curl
OPENSSL=/usr/bin/openssl
TSA_URL=http://timestamp.apple.com/ts01
DER_BIN=""
CMS_BIN=""
MAX_IN=65536
MAX_OUT=262144
SHA256_OID=2.16.840.1.101.3.4.2.1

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

# build_tools <dir>: compile der.swift and sign-index.swift into <dir>.
build_tools() {
	if ! /usr/bin/xcrun swiftc -O "$CMS_DIR/der.swift" -o "$1/der" >"$1/swiftc.log" 2>&1 ||
		! /usr/bin/xcrun swiftc -O "$CMS_DIR/sign-index.swift" -o "$1/cms" >>"$1/swiftc.log" 2>&1; then
		sed 's/^/    /' "$1/swiftc.log" >&2
		return 1
	fi
	DER_BIN="$1/der" CMS_BIN="$1/cms"
}

# keychain_sign <identity> <in> <out>: the real signer.
keychain_sign() { "$CMS_BIN" sign "$1" "$2" "$3"; }

# tsa_post <query> <reply>: one bounded request, no redirects, http only.
tsa_post() {
	"$CURL" -fsS --proto =http --max-redirs 0 --connect-timeout 10 --max-time 30 --max-filesize 65536 \
		-H 'Content-Type: application/timestamp-query' --data-binary "@$1" -o "$2" "$TSA_URL"
}

# inspect_problems <p7m> <in>: prints one line per failed check of step 4.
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
		echo "    the embedded content is not byte-identical to --in"
	fi
}

# sign_index <args...>: steps 1 to 5 of the header.
sign_index() {
	local in="" out="" identity="" team="" size tool dir name work hash attempt status imprint problems tmp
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
	if [ ! -r "$in" ] || ! head -c 1 "$in" >/dev/null 2>&1; then die "--in is not readable: $in"; fi
	size="$(/usr/bin/stat -f %z "$in")"
	[ "$size" -ge 1 ] && [ "$size" -le "$MAX_IN" ] || die "--in is $size bytes, not 1 to $MAX_IN: $in"
	[ ! -e "$out" ] && [ ! -L "$out" ] || die "--out already exists: $out"
	name="$(basename "$out")"
	[[ "$name" =~ ^k3sm_(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-rc\.(0|[1-9][0-9]{0,3}))?_release-index\.p7m$ ]] ||
		die "--out is not named k3sm_<version>_release-index.p7m: $name"
	dir="$(dirname "$out")"
	[ -d "$dir" ] && [ ! -L "$dir" ] || die "the --out directory is not a directory: $dir"
	[ "$(/usr/bin/stat -f %u "$dir")" = "$(id -u)" ] && [ "$(/usr/bin/stat -f %Lp "$dir")" = 700 ] ||
		die "the --out directory is not private to this user (owner $(id -u), mode 0700): $dir"
	for tool in "$OPENSSL" /usr/bin/security /usr/bin/xcrun /usr/bin/shasum; do
		[ -x "$tool" ] || die "missing tool: $tool"
	done

	work="$(mktemp -d)"
	tmp=""
	# shellcheck disable=SC2064 # expand now: work is local
	trap "rm -rf '$work'; [ -z \"\${tmp:-}\" ] || rm -f \"\$tmp\"" EXIT
	if [ -z "$CMS_BIN" ]; then
		echo "==> compile the CMS tools"
		build_tools "$work" || die "could not compile hack/release-index-cms; nothing was signed"
	fi

	echo "==> sign $(basename "$in") as \"$identity\""
	"$SIGNER" "$identity" "$in" "$work/signed.p7m" || die "the signer failed; nothing was written"
	[ -s "$work/signed.p7m" ] || die "the signer wrote nothing; nothing was written"

	echo "==> timestamp the signature ($TSA_URL)"
	"$DER_BIN" signature "$work/signed.p7m" "$work/signature.bin" || die "no signature value in the signer's output"
	hash="$(/usr/bin/shasum -a 256 "$work/signature.bin" | cut -d' ' -f1)"
	"$OPENSSL" ts -query -data "$work/signature.bin" -sha256 -cert -out "$work/query.tsq" 2>"$work/ts.log" ||
		die "openssl ts -query failed"
	for attempt in 1 2; do
		rm -f "$work/reply.tsr"
		tsa_post "$work/query.tsq" "$work/reply.tsr" && break
		[ "$attempt" = 1 ] || die "the timestamp request failed twice; nothing was written"
		echo "    the timestamp request failed; retrying once" >&2
	done
	status="$("$CMS_BIN" reply-status "$work/reply.tsr" 2>&1)" || die "the timestamp reply is unreadable: $status"
	case "$status" in 0 | 1) ;; *) die "the timestamp authority refused the request (PKIStatus $status); nothing was written" ;; esac
	"$OPENSSL" ts -reply -in "$work/reply.tsr" -token_out -out "$work/token.der" 2>"$work/ts.log" ||
		die "the timestamp reply holds no token"
	imprint="$("$CMS_BIN" imprint "$work/token.der" 2>&1)" || die "the timestamp token is unreadable: $imprint"
	[ "$imprint" = "$SHA256_OID $hash" ] ||
		die "the timestamp token's imprint is '$imprint', not SHA-256 $hash of the signature sent; nothing was written"
	"$DER_BIN" add-token "$work/signed.p7m" "$work/token.der" "$work/stamped.p7m" || die "could not add the token"

	echo "==> check the signed index"
	problems="$(inspect_problems "$work/stamped.p7m" "$in")"
	[ -z "$problems" ] || { printf '%s\n' "$problems" >&2; die "the signed index fails its checks; nothing was written"; }

	echo "==> write $out"
	tmp="$(mktemp "$dir/.sign-index.XXXXXX")" || die "cannot create a temporary file in $dir"
	cat "$work/stamped.p7m" >"$tmp"
	chmod 0644 "$tmp"
	/bin/ln "$tmp" "$out" 2>/dev/null || die "--out appeared while signing; nothing was replaced: $out"
	rm -f "$tmp"
	tmp=""
	/usr/bin/cmp -s "$out" "$work/stamped.p7m" || { rm -f "$out"; die "the written file differs from the checked one"; }
	echo "    $(/usr/bin/shasum -a 256 "$out")"
}

# The helpers inside are called through check, SIGNER and CURL; the checks
# eval single-quoted conditions at check time.
# shellcheck disable=SC2016,SC2329
self_test() {
	local T pass=0 fail=0 dir in out id team rc log
	T="$(mktemp -d)"
	# shellcheck disable=SC2064 # expand now: T is local
	trap "chmod -R u+rwx '$T' 2>/dev/null; rm -rf '$T'" EXIT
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
	build_tools "$T/tools" || { echo "FAIL compile"; return 1; }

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

	# fake_sign <identity> <in> <out>: FAKE_SIGN picks ok, fail, sha1, two or other.
	fake_sign() {
		local md=sha256 data="$2" extra=()
		case "$FAKE_SIGN" in
		fail) return 1 ;;
		sha1) md=sha1 ;;
		two) extra=(-signer "$T/keys/leaf2.pem" -inkey "$T/keys/leaf2.key") ;;
		other) data="$T/other.bin" ;;
		esac
		# -stream writes indefinite lengths, as CMSEncoder may; normalize must undo them.
		"$OPENSSL" cms -sign -binary -nodetach -stream -md "$md" -outform DER -signer "$T/keys/leaf.pem" \
			-inkey "$T/keys/leaf.key" ${extra[@]+"${extra[@]}"} -certfile "$T/keys/chain.pem" -in "$data" -out "$3.ber" 2>/dev/null
		echo "$1" >"$T/signer-identity"
		"$CMS_BIN" normalize "$3.ber" "$3"
	}
	# fake_curl <curl args>: FAKE_TSA picks ok, flaky, http-fail, rejected or imprint.
	fake_curl() {
		local q="" o="" url=""
		printf '%s\n' "$*" >>"$T/curl-calls"
		while [ "$#" -gt 0 ]; do
			case "$1" in
			--data-binary) q="${2#@}"; shift ;;
			-o) o="$2"; shift ;;
			http*) url="$1" ;;
			esac
			shift
		done
		[ "$url" = "$TSA_URL" ] || return 2
		case "$FAKE_TSA" in
		http-fail) return 22 ;;
		flaky) [ -e "$T/flaked" ] || { : >"$T/flaked"; return 28; } ;;
		rejected) "$OPENSSL" ts -reply -config "$T/keys/tsa-sha1.cnf" -queryfile "$q" -out "$o" 2>/dev/null; return ;;
		imprint) q="$T/other.tsq" ;;
		esac
		"$OPENSSL" ts -reply -config "$T/keys/tsa.cnf" -queryfile "$q" -out "$o" 2>/dev/null
	}

	in="$T/k3sm_1.2.3_release-index.json"
	printf '{"schema":"k3sm.release-index/v1","tag":"v1.2.3"}\n' >"$in"
	# run_case <name> <sign-mode> <tsa-mode> [sign_index args]: a fresh private
	# output directory $T/<name>, the result in rc and log.
	run_case() {
		local name="$1" sm="$2" tm="$3"
		shift 3
		dir="$T/$name"
		mkdir -m 700 "$dir"
		out="$dir/k3sm_1.2.3_release-index.p7m"
		rm -f "$T/curl-calls" "$T/flaked"
		rc=0
		log="$(SIGNER=fake_sign CURL=fake_curl FAKE_SIGN="$sm" FAKE_TSA="$tm" sign_index "$@" 2>&1)" || rc=$?
	}
	# empty_dir: the case's directory holds nothing (no output, no temporary).
	empty_dir() { [ -z "$(ls -A "$dir")" ]; }
	refused() { [ "$rc" != 0 ] && has_text "$log" "$1" && empty_dir; }

	# The happy path.
	run_case ok ok ok --in "$in" --out "$T/ok/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "happy path: exit 0" [ "$rc" = 0 ]
	check "happy path: exactly one file, the --out name" [ "$(ls -A "$dir")" = k3sm_1.2.3_release-index.p7m ]
	check "happy path: mode 0644" [ "$(/usr/bin/stat -f %Lp "$out" 2>/dev/null)" = 644 ]
	check "happy path: the signer got the identity" [ "$(cat "$T/signer-identity" 2>/dev/null)" = "$id" ]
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

	# The argument refusals.
	run_case missing-in ok ok --in "$T/no-such.json" --out "$T/missing-in/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses a missing --in" refused "--in is not a regular file"
	cp "$in" "$T/unreadable.json"
	chmod 000 "$T/unreadable.json"
	run_case unreadable-in ok ok --in "$T/unreadable.json" --out "$T/unreadable-in/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses an unreadable --in" refused "--in is not readable"
	mkdir -m 700 "$T/exists"
	printf 'old\n' >"$T/exists/k3sm_1.2.3_release-index.p7m"
	rc=0; log="$(SIGNER=fake_sign CURL=fake_curl FAKE_SIGN=ok FAKE_TSA=ok sign_index --in "$in" \
		--out "$T/exists/k3sm_1.2.3_release-index.p7m" --identity "$id" --team-id "$team" 2>&1)" || rc=$?
	check "refuses an existing --out and leaves it unchanged" eval \
		'[ "$rc" != 0 ] && has_text "$log" "--out already exists" && [ "$(cat "$T/exists/k3sm_1.2.3_release-index.p7m")" = old ] && [ "$(ls -A "$T/exists" | wc -l | tr -d " ")" = 1 ]'
	run_case badname ok ok --in "$in" --out "$T/badname/release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses a wrongly named --out" refused "--out is not named k3sm_<version>_release-index.p7m"
	run_case badname-v ok ok --in "$in" --out "$T/badname-v/k3sm_v1.2.3_release-index.p7m" --identity "$id" --team-id "$team"
	check "refuses a --out name with a v-prefixed version" refused "--out is not named"
	mkdir -m 755 "$T/open"
	dir="$T/open"
	rc=0; log="$(SIGNER=fake_sign CURL=fake_curl FAKE_SIGN=ok FAKE_TSA=ok sign_index --in "$in" \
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
	check "a result whose content differs from --in is refused and removed" refused "not byte-identical to --in"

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
