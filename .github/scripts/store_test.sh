#!/bin/bash
# Tests store-secrets.sh and store-sign.sh together: what the first one sends is what the second one installs.
# The certificate and the profiles are throwaway files, and gh is a stand-in. On a Mac in CI, the keychain is real.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in openssl python3; do command -v $tool >/dev/null || { echo "SKIP: no $tool here"; exit 0; }; done
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
# The scripts have a $T of their own.
export STAND_IN=$T RUNNER_TEMP="$T/runner"
unset AGENT_SIGN_BUILD_ENV AGENT_SIGN_REPO
mkdir -p "$T/bin" "$T/sent" "$T/down loads" "$T/home/.config/agent-sign" "$RUNNER_TEMP"
fails=0
# want <exit code> <text in the output> <name> <command...>
want() {
  local code=$1 text=$2 name=$3 got=0 out
  shift 3
  out=$("$@" 2>&1) || got=$?
  if [ "$got" = "$code" ] && [[ "$out" == *"$text"* ]]; then echo "ok: $name"; return; fi
  echo "FAIL: $name: exit $got, want $code with '$text'"; echo "$out"; fails=$((fails + 1))
}
cat >"$T/bin/gh" <<'GH'
#!/bin/bash
set -euo pipefail
case "$1" in
  api) cat "$STAND_IN/guards" ;;
  secret | variable) [ "$2 $4 $5 $6 $7" = "set --repo evanmroche/agent-sign --env ${WANT_ENV:-app-store}" ]; cat >"$STAND_IN/sent/$3" ;;
  *) exit 1 ;;
esac
GH
chmod +x "$T/bin/gh"
secrets() { HOME="$T/home" PATH="$T/bin:$PATH" "$here/store-secrets.sh" "$@"; }
save() { secrets save "$T/down loads" KEY123 12345678-1234-1234-1234-123456789012; }
# profile <file> <bundle ID> <certificate>
profile() {
  python3 -I - "$@" <<'PY'
import datetime, plistlib, sys
path, bundle, cert = sys.argv[1:]
p = {"Name": "Store " + bundle, "UUID": "uuid-" + bundle, "ExpirationDate": datetime.datetime(2099, 1, 1),
     "Entitlements": {"application-identifier": "ABCDE12345." + bundle}, "DeveloperCertificates": [open(cert, "rb").read()]}
with open(path, "wb") as f:
    f.write(b"signed\0" + plistlib.dumps(p) + b"\0end")
PY
}

work=$T/home/.config/agent-sign/store-ci
env=$T/home/.config/agent-sign/store.env
cat >"$env" <<'ENV'
# A comment
AGENT_SIGN_TEAM_ID=ABCDE12345
AGENT_SIGN_BUNDLE_ID="com.example.app"
AGENT_SIGN_DEVICE=0000-PHONE
ENV
want 1 "no private key" "save before request" save
want 0 "request.certSigningRequest" "the request" secrets request
want 1 "earlier request" "a second request keeps the first key" secrets request
want 1 "no AuthKey_KEY123.p8" "no upload key" save
echo KEYTEXT >"$T/down loads/AuthKey_KEY123.p8"
want 1 "exactly one .cer" "no certificate" save
cert="$T/down loads/distribution.cer"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$T/other.pem" -subj "/CN=Other" -outform DER -out "$cert" 2>/dev/null
want 1 "not for the last request" "the certificate of another key" save
# As Apple does it: macOS lists a certificate for codesign only with these uses.
cat >"$T/openssl.cnf" <<'CNF'
[req]
distinguished_name = name
x509_extensions = uses
[name]
[uses]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
openssl req -x509 -new -key "$work/key.pem" -config "$T/openssl.cnf" -subj "/CN=Apple Distribution: A Name (ABCDE12345)" \
  -outform DER -out "$cert" 2>/dev/null
want 1 "does not set AGENT_SIGN_APPLE_ID" "settings with no app number" save
echo AGENT_SIGN_APPLE_ID=1234567890 >>"$env"
profile "$T/down loads/a.mobileprovision" com.example.app "$cert"
profile "$T/down loads/b.mobileprovision" com.example.app.service "$cert"
want 1 "0 profiles for com.example.app.content" "a missing profile" save
profile "$T/down loads/c.mobileprovision" com.example.app.content "$T/other.pem"
want 1 "does not have the new certificate" "a profile with another certificate" save
profile "$T/down loads/c.mobileprovision" com.example.app.content "$cert"
echo branch_policy >"$T/guards"
want 1 "needs a required reviewer" "an environment with no reviewer" save
want 0 "" "nothing was sent until now" [ -z "$(ls "$T/sent")" ]
echo required_reviewers branch_policy >"$T/guards"
want 0 "GitHub has everything" "save" save
want 0 "" "the private key is gone" [ ! -e "$work" ]
want 0 "" "7 secrets and the settings" [ "$(find "$T/sent" -type f | grep -c .)" = 8 ]
want 0 "AGENT_SIGN_PROFILE_SERVICE=uuid-com.example.app.service" "the settings name the profiles" cat "$T/sent/STORE_SETTINGS"
want 1 "" "the settings do not name the iPhone" grep PHONE "$T/sent/STORE_SETTINGS"

# --- The key that can submit goes to another environment.
openssl ecparam -name prime256v1 -genkey -noout -out "$T/submit.p8"
submit_key() { WANT_ENV=app-store-submit secrets submit-key "$1" KEY456 12345678-1234-1234-1234-123456789012; }
mv "$T/sent" "$T/sent.upload" && mkdir "$T/sent"
want 1 "is not a key" "submit-key with another file" submit_key "$env"
want 0 "has the key" "submit-key" submit_key "$T/submit.p8"
want 0 "" "it sends the key as it is" cmp "$T/submit.p8" "$T/sent/STORE_SUBMIT_KEY"
rm -rf "$T/sent" && mv "$T/sent.upload" "$T/sent"

# --- The runner.
if [ "$(uname)" = Darwin ] && [ -n "${CI:-}" ]; then
  listed=(security find-identity -p codesigning)
  text="Apple Distribution: A Name (ABCDE12345)"
else
  # A stand-in, so that the test never touches the keychains of a person.
  cat >"$T/bin/security" <<'STUB'
#!/bin/bash
set -euo pipefail
echo "$*" >>"$STAND_IN/log"
case "$1" in
  create-keychain) touch "$4" ;;
  delete-keychain) rm "$2" ;;
  import) openssl pkcs12 -in "$2" -passin pass:agent-sign -nodes 2>/dev/null | grep 'PRIVATE KEY' >/dev/null ;;
  list-keychains) [ "$#" -gt 3 ] || echo '    "/Users/a name/login.keychain-db"' ;;
esac
STUB
  chmod +x "$T/bin/security"
  export HOME="$T/runner-home"
  listed=(grep -F -- "-s $RUNNER_TEMP/store.keychain-db /Users/a name/login.keychain-db" "$T/log")
  text=""
fi
sign() { PATH="$T/bin:$PATH" "$here/store-sign.sh" "$@"; }
installed="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/agent-sign-CONTENT.mobileprovision"
want 1 "has no STORE_SETTINGS" "an empty environment" sign install "$T/store.env"
for v in "$T/sent"/*; do export "${v##*/}=$(cat "$v")"; done
want 0 "are installed" "install" sign install "$T/store.env"
want 0 "" "the settings are there" cmp "$T/store.env" "$T/sent/STORE_SETTINGS"
want 0 "" "the profile is the one of Apple" cmp "$installed" "$T/down loads/c.mobileprovision"
if [ -n "$text" ]; then
  want 0 "$text" "the keychain has the certificate with its key" security find-identity "$RUNNER_TEMP/store.keychain-db"
  want 0 "store.keychain-db" "macOS looks in the keychain" security list-keychains -d user
fi
want 0 "$text" "codesign can find the certificate" "${listed[@]}"
want 0 "" "no certificate file stays" [ ! -e "$RUNNER_TEMP/store.p12" ]
want 0 "" "remove" sign remove
want 0 "" "no profile stays" [ ! -e "$installed" ]
want 0 "" "no keychain stays" [ ! -e "$RUNNER_TEMP/store.keychain-db" ]
want 0 "" "remove again" sign remove

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo PASS
