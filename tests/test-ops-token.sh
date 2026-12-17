#!/usr/bin/env bash
# Tests for ops-token.sh with fake `curl` and `gh` (no network): the App path signs a JWT GitHub can
# verify, caches the installation token and renews it after the TTL, the PR's own-repo calls keep
# their token, and the dispatch_token path is unchanged. Run: bash tests/test-ops-token.sh
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
FAILS=0
check() {  # check NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2], got [$3]"; FAILS=$((FAILS + 1)); fi
}

openssl genrsa -out "$WORK/key.pem" 2048 2>/dev/null
openssl rsa -in "$WORK/key.pem" -pubout -out "$WORK/pub.pem" 2>/dev/null
mkdir -p "$WORK/bin"
# Fake curl: records each call, answers the installation lookup and the token request, keeps the JWT.
cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/curl.log"
[ -f "$FAKE/curl-fails" ] && exit 22
for a in "$@"; do
  case "$a" in Authorization:\ Bearer\ *) printf '%s' "${a#Authorization: Bearer }" > "$FAKE/jwt" ;; esac
done
case "$*" in
  */app/installations/42/access_tokens*)
    n=$(( $(cat "$FAKE/mints" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE/mints"
    printf '%s' "$*" > "$FAKE/token-request"
    echo "{\"token\": \"ghs_fake$n\", \"expires_at\": \"2026-12-17T21:00:00Z\"}" ;;
  */repos/iblai/iblai-deploy-ops/installation*) echo '{"id": 42}' ;;
  *) exit 22 ;;
esac
EOF
# Fake gh: says which token it got.
printf '#!/usr/bin/env bash\necho "token=$GH_TOKEN"\n' > "$WORK/bin/gh"
chmod +x "$WORK/bin/curl" "$WORK/bin/gh"

run() {  # run SNIPPET with the helper sourced, in a fresh shell, with the step's usual settings
  env -i PATH="$WORK/bin:$PATH" HOME="$HOME" FAKE="$WORK" RUNNER_TEMP="$WORK" REPO_TOKEN=repo-token "$@"
}

# --- App path -----------------------------------------------------------------------------------
APP=(OPS_APP_CLIENT_ID=Iv23test OPS_APP_KEY="$(cat "$WORK/key.pem")" OPS_STATIC_TOKEN= GH_TOKEN=)
out=$(run "${APP[@]}" bash -c 'set -uo pipefail; source "$1/ops-token.sh"; ops_check_inputs && gh run list' _ "$ROOT")
check "App: a deploy-ops call gets a new installation token" "token=ghs_fake1" "$(tail -n1 <<<"$out")"
check "App: the token is masked in the log" "::add-mask::ghs_fake1" "$(grep -m1 add-mask <<<"$out")"
check "App: the token file is private" "600" "$(stat -c %a "$WORK/pr-e2e-ops-token" 2>/dev/null || stat -f %Lp "$WORK/pr-e2e-ops-token")"

out=$(run "${APP[@]}" bash -c 'set -uo pipefail; source "$1/ops-token.sh"; gh api x; gh run view y' _ "$ROOT")
check "App: the token is reused while it is fresh" "1" "$(cat "$WORK/mints")"
check "App: ...by every call" "token=ghs_fake1 token=ghs_fake1" "$(echo $out)"

out=$(run "${APP[@]}" bash -c 'set -uo pipefail; source "$1/ops-token.sh"; GH_TOKEN="$REPO_TOKEN" gh api repos/x/issues' _ "$ROOT")
check "own-repo call keeps the repo token" "token=repo-token" "$out"

# Renewal: a token older than the TTL is replaced.
{ echo $(( $(date +%s) - 3100 )); echo ghs_fake1; } > "$WORK/pr-e2e-ops-token"
out=$(run "${APP[@]}" bash -c 'set -uo pipefail; source "$1/ops-token.sh"; gh run list' _ "$ROOT")
check "App: an old token is renewed" "token=ghs_fake2" "$(tail -n1 <<<"$out")"

# The JWT: signed with the App key (GitHub verifies it with the public key), issued by the client ID,
# valid for at most 10 minutes; the token request asks only for Actions on iblai-deploy-ops.
IFS=. read -r h p s < "$WORK/jwt"
b64d() { local x="${1//-/+}"; x="${x//_//}"; while [ $(( ${#x} % 4 )) -ne 0 ]; do x="$x="; done; printf '%s' "$x" | openssl base64 -d -A; }
b64d "$s" > "$WORK/sig.bin"
verified=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -verify "$WORK/pub.pem" -signature "$WORK/sig.bin" 2>&1)
check "JWT signature verifies with the App's public key" "Verified OK" "$verified"
claims=$(b64d "$p")
check "JWT is issued by the client ID" "Iv23test" "$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["iss"])' "$claims")"
check "JWT lives at most 10 minutes" "True" "$(python3 -c 'import json,sys; c=json.loads(sys.argv[1]); print(0 < c["exp"]-c["iat"] <= 600)' "$claims")"
check "token request: Actions write on iblai-deploy-ops only" "1" \
  "$(grep -c '{"repositories":\["iblai-deploy-ops"\],"permissions":{"actions":"write"}}' "$WORK/token-request")"

# A failed renewal warns and hands out the old token; the call that uses it fails like any API error.
{ echo $(( $(date +%s) - 3100 )); echo ghs_fake2; } > "$WORK/pr-e2e-ops-token"
touch "$WORK/curl-fails"
out=$(run "${APP[@]}" bash -c 'set -uo pipefail; source "$1/ops-token.sh"; gh run list' _ "$ROOT" 2>&1)
check "App: a failed renewal warns" "1" "$(grep -c "couldn't make" <<<"$out")"
check "App: ...and falls back to the old token" "token=ghs_fake2" "$(tail -n1 <<<"$out")"
rm -f "$WORK/curl-fails" "$WORK/pr-e2e-ops-token"

# --- dispatch_token path (unchanged behaviour) --------------------------------------------------
: > "$WORK/curl.log"
out=$(run OPS_STATIC_TOKEN=pat-token GH_TOKEN=pat-token bash -c 'set -uo pipefail; source "$1/ops-token.sh"; ops_check_inputs && gh run list' _ "$ROOT")
check "dispatch_token: calls use it" "token=pat-token" "$out"
check "dispatch_token: no App calls" "0" "$(wc -l < "$WORK/curl.log" | tr -d ' ')"

# --- inputs -------------------------------------------------------------------------------------
out=$(run OPS_STATIC_TOKEN= bash -c 'source "$1/ops-token.sh"; ops_check_inputs; echo "rc=$?"' _ "$ROOT")
check "no token and no App is refused" "rc=1" "$(tail -n1 <<<"$out")"
out=$(run OPS_APP_CLIENT_ID=Iv23test OPS_STATIC_TOKEN= bash -c 'source "$1/ops-token.sh"; ops_check_inputs; echo "rc=$?"' _ "$ROOT")
check "half an App is refused" "rc=1" "$(tail -n1 <<<"$out")"

echo
[ "$FAILS" -eq 0 ] && echo "all ops-token tests passed" || { echo "$FAILS failed"; exit 1; }
