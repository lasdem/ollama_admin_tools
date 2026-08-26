#!/usr/bin/env bash

# ==============================================================================
# auth.sh - request a temporary IP whitelist from the Ollama proxy.
#
# The proxy leaves read operations open and protects mutating ones. A successful
# call whitelists this machine's address for several hours, which is why running
# this once per working day is enough; there is no token or cookie to keep.
#
# The key is never embedded in this file, and never appears on a command line,
# because the process list is readable by every user on a shared machine.
# ==============================================================================

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
if [[ ! -f "${SCRIPT_DIR}/ollama_common.sh" ]]; then
    printf 'Error: required file %s/ollama_common.sh is missing.\n' "$SCRIPT_DIR" >&2
    exit 2
fi
# shellcheck source=ollama_common.sh
source "${SCRIPT_DIR}/ollama_common.sh"

show_help() {
cat << EOF
Request a temporary IP whitelist from the Ollama proxy.

USAGE:
  $0 [OPTIONS]

OPTIONS:
  -s, --status   Report whether privileged operations are currently permitted,
                 without authenticating.
  -h, --help     Display this help menu and exit.

KEY LOOKUP, in order:
  1. \$OLLAMA_PROXY_KEY
  2. \${XDG_CONFIG_HOME:-\$HOME/.config}/ollama-admin-tools/proxy_key
  3. ${SCRIPT_DIR}/.ollama_proxy_key

  The key file should contain the key on a single line and be readable only by
  you (chmod 600). To rotate the key, edit that file; nothing else changes.

EXIT CODES:
  0 success, 1 authentication refused, 2 no key or missing dependency,
  3 server unreachable.
EOF
}

MODE="auth"
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) show_help; exit "$OLLAMA_EXIT_OK" ;;
        -s|--status) MODE="status"; shift ;;
        *) printf 'Error: Unrecognized argument %s\n\n' "$1" >&2; show_help >&2; exit "$OLLAMA_EXIT_USAGE" ;;
    esac
done

setup_term
trap 'ollama_common_cleanup' EXIT

# Dependencies and the base URL are resolved here; the auth call itself is made
# below rather than by the preflight, so its result can be reported properly.
ollama_preflight

if [[ "$MODE" == "status" ]]; then
    # The probe deliberately asks for a model that cannot exist, so any status
    # other than 401 or 403 means access is granted. Printing that status here
    # would look like a failure, so only the outcome is reported.
    if proxy_access_ok; then
        printf '%sPrivileged operations are permitted%s on %s.\n' \
            "$GREEN" "$RESET" "$OLLAMA_API_BASE"
        exit "$OLLAMA_EXIT_OK"
    fi
    printf '%sPrivileged operations are declined%s on %s (HTTP %s).\n' \
        "$YELLOW" "$RESET" "$OLLAMA_API_BASE" "$API_STATUS"
    printf "Run '%s' to authenticate.\n" "$0"
    exit "$OLLAMA_EXIT_USAGE"
fi

if ! proxy_key_available; then
    printf 'Error: No proxy key found. Searched:\n' >&2
    printf '  $OLLAMA_PROXY_KEY\n' >&2
    proxy_key_paths | while read -r p; do printf '  %s\n' "$p" >&2; done
    printf "\nCreate the key file and restrict it:\n" >&2
    printf "  printf '%%s\\\\n' 'YOUR_KEY' > %s/.ollama_proxy_key\n" "$SCRIPT_DIR" >&2
    printf '  chmod 600 %s/.ollama_proxy_key\n' "$SCRIPT_DIR" >&2
    exit "$OLLAMA_EXIT_DEPENDENCY"
fi

printf 'Authenticating against %s...\n' "$OLLAMA_API_BASE"
if ollama_proxy_auth; then
    if proxy_access_ok; then
        printf '%sPrivileged operations are now permitted.%s\n' "$GREEN" "$RESET"
    else
        printf '%sThe server accepted the key but still declines privileged operations.%s\n' \
            "$YELLOW" "$RESET" >&2
    fi
    exit "$OLLAMA_EXIT_OK"
fi

printf 'Authentication failed (HTTP %s).\n' "${API_STATUS:-unknown}" >&2
if [[ "${API_STATUS:-}" == "401" || "${API_STATUS:-}" == "403" ]]; then
    printf 'The key was refused. Check the key file contents.\n' >&2
    exit "$OLLAMA_EXIT_USAGE"
fi
exit "$OLLAMA_EXIT_UNREACHABLE"
