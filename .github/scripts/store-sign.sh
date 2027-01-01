#!/bin/bash
# Installs the certificate and the profiles of the App Store on a GitHub runner, for app/build.sh archive.
#   .github/scripts/store-sign.sh install <settings file>
#       Makes a keychain with the certificate, installs the three profiles, and writes the settings for build.sh.
#   .github/scripts/store-sign.sh remove
#       Deletes the keychain and the profiles.
# It needs $RUNNER_TEMP, and the secrets that store-secrets.sh makes. Only the workflow app-store uses it.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/release-lib.sh"
keychain=$RUNNER_TEMP/store.keychain-db
profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"

case "${1:-}" in
  install)
    settings=$2
    for v in STORE_SETTINGS STORE_CERTIFICATE STORE_PROFILE_APP STORE_PROFILE_SERVICE STORE_PROFILE_CONTENT; do
      [ -n "${!v:-}" ] || die "the environment app-store has no $v. Run store-secrets.sh"
    done
    umask 077
    printf '%s\n' "$STORE_SETTINGS" >"$settings"
    mkdir -p "$profiles"
    for v in APP SERVICE CONTENT; do
      name=STORE_PROFILE_$v
      printf '%s' "${!name}" | base64 --decode >"$profiles/agent-sign-$v.mobileprovision" || die "$name is not base64"
    done
    p12=$RUNNER_TEMP/store.p12
    trap 'rm -f "$p12"' EXIT
    printf '%s' "$STORE_CERTIFICATE" | base64 --decode >"$p12" || die "STORE_CERTIFICATE is not base64"
    password=$(openssl rand -hex 24)
    security create-keychain -p "$password" "$keychain"
    security set-keychain-settings -lut 3600 "$keychain"
    security unlock-keychain -p "$password" "$keychain"
    # The secret is the whole file. Its password is only there because macOS wants one.
    security import "$p12" -k "$keychain" -f pkcs12 -P agent-sign -T /usr/bin/codesign >/dev/null
    # Without this, codesign waits for a click in a window.
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
    # codesign looks only in the keychains of this list.
    old=()
    while IFS= read -r k; do old+=("$k"); done < <(security list-keychains -d user | sed -E 's/^ *"(.*)"$/\1/')
    security list-keychains -d user -s "$keychain" ${old[@]+"${old[@]}"}
    echo "the certificate and the profiles are installed" ;;
  remove)
    rm -f "$profiles"/agent-sign-*.mobileprovision
    [ ! -e "$keychain" ] || security delete-keychain "$keychain" ;;
  *) die "usage: store-sign.sh install <settings file>, or remove" ;;
esac
