# Sourced by the steps that talk to iblai/iblai-deploy-ops. It defines `gh` so that every call that
# doesn't set GH_TOKEN itself (every call to iblai-deploy-ops) carries a valid token:
#   - with `dispatch_token`: that token, as before;
#   - with `dispatch_app_client_id` + `dispatch_app_key`: an installation token of the deploy dispatch
#     App for iblai-deploy-ops, made here and renewed after 50 minutes. GitHub expires installation
#     tokens after an hour, and this action can wait, poll and download for many hours. Runs started
#     with it belong to the App, so iblai-deploy-ops can tell them from runs started by a person.
# A call that sets GH_TOKEN itself (`GH_TOKEN="$REPO_TOKEN" gh …`, the PR's own repository) keeps it.
#
# Env: OPS_STATIC_TOKEN, OPS_APP_CLIENT_ID, OPS_APP_KEY, REPO_TOKEN, RUNNER_TEMP

OPS_TOKEN_REPO="${OPS_TOKEN_REPO:-iblai/iblai-deploy-ops}"
OPS_TOKEN_TTL="${OPS_TOKEN_TTL:-3000}"   # seconds; renew well before the 60-minute expiry
OPS_API="${OPS_API:-https://api.github.com}"
exec 7>&1                                # fd 7 = the step's own stdout, for ::add-mask:: from inside $(…)

# Either a token or both App inputs, never neither.
ops_check_inputs() {
  if [ -n "${OPS_APP_CLIENT_ID:-}" ] && [ -n "${OPS_APP_KEY:-}" ]; then return 0; fi
  if [ -n "${OPS_APP_CLIENT_ID:-}${OPS_APP_KEY:-}" ]; then
    echo "::error::give both dispatch_app_client_id and dispatch_app_key, or neither"; return 1
  fi
  if [ -n "${OPS_STATIC_TOKEN:-}" ]; then return 0; fi
  echo "::error::give dispatch_app_client_id + dispatch_app_key (or dispatch_token)"; return 1
}

_ops_b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

_ops_json() {  # _ops_json KEY < json  → the value, or nothing
  python3 -c 'import json, sys
try: print(json.load(sys.stdin).get(sys.argv[1]) or "")
except Exception: pass' "$1"
}

# Prints "<epoch>\n<token>" for a new installation token, or fails.
_ops_mint() {
  local now header payload sig jwt inst tok
  now=$(date +%s)
  header=$(printf '{"alg":"RS256","typ":"JWT"}' | _ops_b64url)
  payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$OPS_APP_CLIENT_ID" | _ops_b64url)
  sig=$(printf '%s.%s' "$header" "$payload" \
          | openssl dgst -sha256 -sign <(printf '%s\n' "$OPS_APP_KEY") 2>/dev/null | _ops_b64url) || return 1
  [ -n "$sig" ] || return 1
  jwt="$header.$payload.$sig"
  inst=$(curl -fsS --max-time 30 -H "Authorization: Bearer $jwt" -H "Accept: application/vnd.github+json" \
           "$OPS_API/repos/$OPS_TOKEN_REPO/installation" | _ops_json id) || return 1
  [ -n "$inst" ] || return 1
  tok=$(curl -fsS --max-time 30 -X POST -H "Authorization: Bearer $jwt" -H "Accept: application/vnd.github+json" \
          "$OPS_API/app/installations/$inst/access_tokens" \
          -d "{\"repositories\":[\"${OPS_TOKEN_REPO#*/}\"],\"permissions\":{\"actions\":\"write\"}}" \
          | _ops_json token) || return 1
  [ -n "$tok" ] || return 1
  echo "::add-mask::$tok" >&7
  printf '%s\n%s\n' "$now" "$tok"
}

# The token for iblai-deploy-ops right now. Never fails: if a new App token can't be made it warns and
# prints the old one (or nothing), and the gh call that uses it fails the way any API error does.
ops_token() {
  if [ -z "${OPS_APP_CLIENT_ID:-}" ]; then printf '%s' "${OPS_STATIC_TOKEN:-}"; return 0; fi
  local cache="$RUNNER_TEMP/pr-e2e-ops-token" minted="" tok="" fresh
  if [ -s "$cache" ]; then
    { read -r minted; read -r tok; } < "$cache"
    if [ $(( $(date +%s) - ${minted:-0} )) -lt "$OPS_TOKEN_TTL" ] && [ -n "$tok" ]; then
      printf '%s' "$tok"; return 0
    fi
  fi
  if fresh=$(_ops_mint); then
    (umask 077; printf '%s\n' "$fresh" > "$cache")
    printf '%s' "${fresh#*$'\n'}"
    return 0
  fi
  echo "::warning::couldn't make a ${OPS_TOKEN_REPO} token from the deploy dispatch App" >&2
  printf '%s' "$tok"
}

gh() {
  if [ -n "${GH_TOKEN:-}" ] && [ "$GH_TOKEN" = "${REPO_TOKEN:-}" ]; then
    command gh "$@"
  else
    GH_TOKEN="$(ops_token)" command gh "$@"
  fi
}
