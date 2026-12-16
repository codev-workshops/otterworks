#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Regression tests for the privileged runner's pinned-tree boundary.
# ------------------------------------------------------------------------------
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

PINNED_DIR="${TMP_DIR}/pinned"
ATTACKER_DIR="${TMP_DIR}/attacker"
STUB_DIR="${TMP_DIR}/stubs"
mkdir -p \
  "${PINNED_DIR}/demo-platform/runner" \
  "${PINNED_DIR}/demo-platform/lib" \
  "${PINNED_DIR}/scripts/lib" \
  "${ATTACKER_DIR}/scripts/lib" \
  "${STUB_DIR}"

cp "${ROOT_DIR}/demo-platform/runner/entrypoint.sh" "${PINNED_DIR}/demo-platform/runner/entrypoint.sh"
cp "${ROOT_DIR}/scripts/lib/tenant-common.sh" "${PINNED_DIR}/scripts/lib/tenant-common.sh"
cp "${ROOT_DIR}/demo-platform/lib/control-common.sh" "${PINNED_DIR}/demo-platform/lib/control-common.sh"

ENTRYPOINT="${PINNED_DIR}/demo-platform/runner/entrypoint.sh"
DEPLOY_SCRIPT="${PINNED_DIR}/scripts/deploy-tenant.sh"
GIT_MARKER_FILE="${TMP_DIR}/git-called"
ATTACKER_MARKER_FILE="${TMP_DIR}/attacker-sourced"
DEPLOY_ARGS_FILE="${TMP_DIR}/deploy-args"
DEPLOY_PATH_FILE="${TMP_DIR}/deploy-path"
TOKEN_STATE_FILE="${TMP_DIR}/github-token-state"
REPO_URL_STATE_FILE="${TMP_DIR}/repo-url-state"
RUN_LOG="${TMP_DIR}/runner.log"
PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf '  ok   - %s\n' "$1"
}

nope() {
  FAIL=$((FAIL + 1))
  printf '  FAIL - %s\n' "$1"
}

check_eq() {
  local label="$1" actual="$2" expected="$3"
  if [ "${actual}" = "${expected}" ]; then
    ok "${label}"
  else
    nope "${label} (expected '${expected}', got '${actual}')"
  fi
}

check_absent() {
  local label="$1" path="$2"
  if [ ! -e "${path}" ]; then
    ok "${label}"
  else
    nope "${label}"
  fi
}

check_arg() {
  local label="$1" arg="$2"
  if grep -Fqx -- "${arg}" "${DEPLOY_ARGS_FILE}"; then
    ok "${label}"
  else
    nope "${label}"
  fi
}

cat_marker() {
  # shellcheck disable=SC2016
  printf '%s\n' 'printf "attacker sourced\n" > "$ATTACKER_MARKER_FILE"' \
    > "${ATTACKER_DIR}/scripts/lib/tenant-common.sh"
}

cat_stub_commands() {
  local command
  for command in aws kubectl helm git; do
    # shellcheck disable=SC2016
    printf '%s\n' \
      '#!/usr/bin/env bash' \
      'if [ "${0##*/}" = git ]; then : > "${GIT_MARKER_FILE:?}"; fi' \
      'exit 0' > "${STUB_DIR}/${command}"
    chmod +x "${STUB_DIR}/${command}"
  done
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'printf "{}\n"' > "${STUB_DIR}/jq"
  chmod +x "${STUB_DIR}/jq"
}

cat_deploy_stub() {
  # shellcheck disable=SC2016
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'printf "%s\n" "$0" > "$DEPLOY_PATH_FILE"' \
    'printf "%s\n" "$@" > "$DEPLOY_ARGS_FILE"' \
    'if [[ ${GITHUB_TOKEN+x} ]]; then printf "set\n"; else printf "unset\n"; fi > "$TOKEN_STATE_FILE"' \
    'if [[ ${REPO_HTTPS_URL+x} ]]; then printf "set\n"; else printf "unset\n"; fi > "$REPO_URL_STATE_FILE"' \
    > "${DEPLOY_SCRIPT}"
  chmod +x "${DEPLOY_SCRIPT}"
}

run_entrypoint() {
  local branch="$1"
  env -i \
    PATH="${STUB_DIR}:${PATH}" \
    HOME="${TMP_DIR}" \
    OP=deploy \
    TENANT_ID=a01 \
    TENANT_BRANCH="${branch}" \
    GITHUB_TOKEN=x \
    REPO_HTTPS_URL=https://example.invalid/r \
    REPO_DIR="${ATTACKER_DIR}" \
    DB_PASSWORD=p \
    KUBERNETES_SERVICE_HOST=127.0.0.1 \
    GIT_MARKER_FILE="${GIT_MARKER_FILE}" \
    ATTACKER_MARKER_FILE="${ATTACKER_MARKER_FILE}" \
    DEPLOY_PATH_FILE="${DEPLOY_PATH_FILE}" \
    DEPLOY_ARGS_FILE="${DEPLOY_ARGS_FILE}" \
    TOKEN_STATE_FILE="${TOKEN_STATE_FILE}" \
    REPO_URL_STATE_FILE="${REPO_URL_STATE_FILE}" \
    "${ENTRYPOINT}" > "${RUN_LOG}" 2>&1
}

cat_marker
cat_stub_commands
cat_deploy_stub

printf 'runner pinned-tree boundary\n'
if run_entrypoint workshop-a01; then
  ok "valid branch deploy exits successfully"
else
  nope "valid branch deploy exits successfully"
  printf '%s\n' "$(cat "${RUN_LOG}")"
fi
check_eq "deploy script came from the pinned tree" "$(<"${DEPLOY_PATH_FILE}")" "${DEPLOY_SCRIPT}"
check_arg "deploy receives --branch" "--branch"
check_arg "deploy receives the requested branch" "workshop-a01"
check_eq "deploy sees GITHUB_TOKEN unset" "$(<"${TOKEN_STATE_FILE}")" "unset"
check_eq "deploy sees REPO_HTTPS_URL unset" "$(<"${REPO_URL_STATE_FILE}")" "unset"
check_absent "git was never invoked" "${GIT_MARKER_FILE}"
check_absent "attacker helper was never sourced" "${ATTACKER_MARKER_FILE}"

for invalid_branch in 'workshop-../x' '-x'; do
  rm -f "${DEPLOY_PATH_FILE}" "${DEPLOY_ARGS_FILE}"
  if run_entrypoint "${invalid_branch}"; then
    nope "rejects TENANT_BRANCH '${invalid_branch}'"
  else
    ok "rejects TENANT_BRANCH '${invalid_branch}'"
  fi
  check_absent "does not call deploy for '${invalid_branch}'" "${DEPLOY_PATH_FILE}"
done

printf '%s\n' "results: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
