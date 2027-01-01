#!/bin/bash
# Puts what the workflow app-store needs from Apple into the environment app-store of the repo on GitHub.
# The owner runs it once, and again each year, when the certificate and the profiles end. See CONTRIBUTING.md.
#   .github/scripts/store-secrets.sh request
#       Makes a private key, and a request for a certificate. Apple needs only the request.
#   .github/scripts/store-secrets.sh save <folder> <key ID> <issuer ID>
#       Reads from the folder: one .cer, the three .mobileprovision of the app and its extensions, and
#       AuthKey_<key ID>.p8. It checks that they fit together, sends them to GitHub, and deletes the private key.
#   .github/scripts/store-secrets.sh submit-key <AuthKey_....p8> <key ID> <issuer ID>
#       Sends the key with the role App Manager to the environment app-store-submit.
# The settings of the app come from ~/.config/agent-sign/store.env, or the file in $AGENT_SIGN_BUILD_ENV.
# It needs openssl, python3, and gh with a login that can change the settings of the repo.
set -euo pipefail
die() { echo "store-secrets.sh: $*" >&2; exit 1; }
work=$HOME/.config/agent-sign/store-ci
repo=${AGENT_SIGN_REPO:-evanmroche/agent-sign}
umask 077
# check_ids <key ID> <issuer ID>
check_ids() {
  [[ "$1" =~ ^[A-Za-z0-9]+$ ]] || die "the key ID has only letters and digits"
  [[ "$2" =~ ^[A-Fa-f0-9-]{36}$ ]] || die "the issuer ID has 36 characters, as 12345678-1234-1234-1234-123456789012"
}
# guarded <environment>: stops when no person guards it. The reviewer guards the secrets, so it must be there first.
guarded() {
  local guards
  guards=$(gh api "repos/$repo/environments/$1" --jq '[.protection_rules[].type] | join(" ")') ||
    die "the repo $repo has no environment $1"
  [[ " $guards " == *" required_reviewers "* ]] || die "the environment $1 needs a required reviewer first"
}

case "${1:-}" in
  request)
    mkdir -p "$work"
    [ ! -e "$work/key.pem" ] || die "$work/key.pem is there from an earlier request. Use it, or delete it"
    openssl req -new -newkey rsa:2048 -nodes -keyout "$work/key.pem" -out "$work/request.certSigningRequest" \
      -subj "/CN=Agent Sign CI" 2>/dev/null || die "openssl made no request"
    echo "Upload this file to Apple: $work/request.certSigningRequest" ;;
  save)
    [ $# = 4 ] || die "usage: store-secrets.sh save <folder> <key ID> <issuer ID>"
    from=$2 key_id=$3 issuer=$4 settings=${AGENT_SIGN_BUILD_ENV:-$HOME/.config/agent-sign/store.env}
    check_ids "$key_id" "$issuer"
    [ -f "$work/key.pem" ] || die "there is no private key. Run: store-secrets.sh request"
    [ -f "$settings" ] || die "there is no settings file $settings"
    [ -f "$from/AuthKey_$key_id.p8" ] || die "$from has no AuthKey_$key_id.p8"
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    set -- "$from"/*.cer
    { [ $# = 1 ] && [ -f "$1" ]; } || die "$from must have exactly one .cer"
    openssl x509 -inform DER -in "$1" -out "$T/cert.pem" 2>/dev/null || die "$1 is not a certificate"
    [ "$(openssl x509 -in "$T/cert.pem" -noout -pubkey)" = "$(openssl pkey -in "$work/key.pem" -pubout)" ] ||
      die "$1 is not for the last request"
    # It finds the profile of each part, checks that it has the certificate, and writes the settings with the names.
    python3 -I - "$settings" "$from" "$1" "$T" <<'PY' || die "the files do not fit together. Nothing was sent"
import glob, os, plistlib, shutil, sys
settings, folder, cert, out = sys.argv[1:]
lines = [l.strip() for l in open(settings) if l.strip() and not l.lstrip().startswith("#")]
values = {k.strip(): v.strip().strip("\"'") for k, _, v in (l.partition("=") for l in lines)}
for name in ("AGENT_SIGN_TEAM_ID", "AGENT_SIGN_BUNDLE_ID", "AGENT_SIGN_APPLE_ID"):
    if not values.get(name):
        sys.exit("%s does not set %s" % (settings, name))
# The profiles are new, and GitHub does not need to know the iPhone.
for name in list(values):
    if name == "AGENT_SIGN_DEVICE" or name.startswith("AGENT_SIGN_PROFILE_"):
        del values[name]
der = open(cert, "rb").read()
known = {}
for path in glob.glob(os.path.join(glob.escape(folder), "*.mobileprovision")):
    data = open(path, "rb").read()  # a signed message around a property list
    p = plistlib.loads(data[data.index(b"<?xml"):data.index(b"</plist>") + 8])
    known.setdefault(p["Entitlements"]["application-identifier"].partition(".")[2], []).append((path, p))
for part, end in (("APP", ""), ("SERVICE", ".service"), ("CONTENT", ".content")):
    bundle = values["AGENT_SIGN_BUNDLE_ID"] + end
    found = known.get(bundle, [])
    if len(found) != 1:
        sys.exit("the folder has %d profiles for %s, not one" % (len(found), bundle))
    path, p = found[0]
    if der not in p.get("DeveloperCertificates", []):
        sys.exit("the profile for %s does not have the new certificate" % bundle)
    shutil.copyfile(path, os.path.join(out, part))
    values["AGENT_SIGN_PROFILE_" + part] = p["UUID"]
    print("%s: profile %s, until %s" % (bundle, p["Name"], p["ExpirationDate"].date()))
with open(os.path.join(out, "settings"), "w") as f:
    f.writelines("%s=%s\n" % pair for pair in values.items())
PY
    # macOS reads only the old algorithms. The secret is the whole file, so its password is no secret.
    openssl pkcs12 -export -inkey "$work/key.pem" -in "$T/cert.pem" -out "$T/p12" -passout pass:agent-sign \
      -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 || die "openssl cannot pack the certificate"
    guarded app-store
    secret() { gh secret set "$1" --repo "$repo" --env app-store; }
    base64 <"$T/p12" | tr -d '\n' | secret STORE_CERTIFICATE
    for part in APP SERVICE CONTENT; do base64 <"$T/$part" | tr -d '\n' | secret "STORE_PROFILE_$part"; done
    secret STORE_UPLOAD_KEY <"$from/AuthKey_$key_id.p8"
    printf '%s' "$key_id" | secret STORE_UPLOAD_KEY_ID
    printf '%s' "$issuer" | secret STORE_UPLOAD_ISSUER
    gh variable set STORE_SETTINGS --repo "$repo" --env app-store <"$T/settings"
    rm -rf "$work"
    echo "GitHub has everything. Now delete $from/AuthKey_$key_id.p8" ;;
  submit-key)
    [ $# = 4 ] || die "usage: store-secrets.sh submit-key <AuthKey_....p8> <key ID> <issuer ID>"
    check_ids "$3" "$4"
    openssl pkey -in "$2" -noout 2>/dev/null || die "$2 is not a key"
    guarded app-store-submit
    secret() { gh secret set "$1" --repo "$repo" --env app-store-submit; }
    secret STORE_SUBMIT_KEY <"$2"
    printf '%s' "$3" | secret STORE_SUBMIT_KEY_ID
    printf '%s' "$4" | secret STORE_SUBMIT_ISSUER
    echo "GitHub has the key. Now delete $2" ;;
  *) die "usage: store-secrets.sh request, save, or submit-key" ;;
esac
