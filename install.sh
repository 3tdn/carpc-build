#!/usr/bin/env bash
# =============================================================================
#  install.sh - CarPC HMI Deployment Orchestrator
#
#  Usage:
#    sudo ./install.sh             # Fresh installation
#    sudo ./install.sh --update    # Pull latest code and restart services
#
#  Prerequisites: git, python3, pip3 (python3-pip), nginx, systemd, gettext-base
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

# ── Constants ─────────────────────────────────────────────────────────────────
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly CONFIG_FILE="${SCRIPT_DIR}/config.env"
readonly DEPLOY_DIR="${SCRIPT_DIR}/deploy"
readonly LOG_DIR="/var/log/carpc"
readonly LOG_FILE="${LOG_DIR}/install.log"

# ── ANSI colours ──────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'

# ── Logging helpers ───────────────────────────────────────────────────────────
log_info()  { printf "${BLUE}[INFO]${NC}  %s\n"             "$*";       }
log_ok()    { printf "${GREEN}[OK]${NC}    %s\n"             "$*";       }
log_warn()  { printf "${YELLOW}[WARN]${NC}  %s\n"           "$*";       }
log_error() { printf "${RED}[ERROR]${NC} %s\n"              "$*" >&2;   }
log_step()  { printf "\n${BOLD}── %s${NC}\n"                "$*";       }
die()       { log_error "$*"; exit 1; }

# ── Error trap ────────────────────────────────────────────────────────────────
_on_error() {
    log_error "Deployment failed at line ${BASH_LINENO[0]} in ${BASH_SOURCE[1]:-install.sh}."
    log_error "Run with 'bash -x ./install.sh' for full trace."
}
trap '_on_error' ERR

# =============================================================================
#  Argument parsing
# =============================================================================
UPDATE_MODE=false

for arg in "$@"; do
    case "$arg" in
        --update) UPDATE_MODE=true ;;
        --help|-h)
            printf "Usage: sudo %s [--update]\n\n" "$(basename "$0")"
            printf "  (no flags)   Fresh installation into INSTALL_ROOT.\n"
            printf "  --update     Fetch latest code and restart services.\n"
            exit 0
            ;;
        *) die "Unknown argument: '${arg}'. Try --help." ;;
    esac
done

# =============================================================================
#  load_config  - source config.env and validate required variables
# =============================================================================
load_config() {
    log_step "Loading configuration"

    [[ -f "${CONFIG_FILE}" ]] || die "Config file not found: ${CONFIG_FILE}"

    # shellcheck source=config.env
    source "${CONFIG_FILE}"
    log_ok "Sourced ${CONFIG_FILE}"

    # Validate all required variables are non-empty
    local -a required=(
        BACKEND_REPO_URL  FRONTEND_REPO_URL
        INSTALL_ROOT      BACKEND_DIR       FRONTEND_DIR  VENV_DIR
        BACKEND_HOST      BACKEND_PORT      BACKEND_WORKERS
        SERVICE_USER      SERVICE_GROUP
        NGINX_SERVER_NAME NGINX_HTTP_PORT
        NGINX_CONF_DEST   NGINX_CONF_LINK   SYSTEMD_UNIT_DEST
    )
    local missing=()
    for var in "${required[@]}"; do
        [[ -n "${!var:-}" ]] || missing+=("$var")
    done
    (( ${#missing[@]} == 0 )) || die "Missing required config variables: ${missing[*]}"

    # Sanity-check: backend must never bind on a public interface
    [[ "${BACKEND_HOST}" == "127.0.0.1" || "${BACKEND_HOST}" == "::1" ]] \
        || log_warn "BACKEND_HOST is '${BACKEND_HOST}' - consider 127.0.0.1 to avoid exposing uvicorn directly."

    log_ok "Configuration validated"
}

# =============================================================================
#  check_dependencies  - verify required tools are present
# =============================================================================
check_dependencies() {
    log_step "Checking system dependencies"

    [[ $EUID -eq 0 ]] || die "This script must be run as root (e.g. sudo ./install.sh)"

    local -a required_cmds=(git python3 pip3 nginx systemctl envsubst)
    local missing=()
    for cmd in "${required_cmds[@]}"; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done

    if (( ${#missing[@]} > 0 )); then
        log_error "Missing commands: ${missing[*]}"
        log_error "On Debian/Ubuntu: apt-get install -y git python3 python3-pip nginx gettext-base"
        exit 1
    fi

    # python3-venv is a separate package on Debian/Ubuntu - check before trying venv
    if ! python3 -c "import venv" &>/dev/null; then
        log_error "python3-venv module is not available."
        log_error "On Debian/Ubuntu: apt-get install -y python3-venv"
        exit 1
    fi

    # Nginx must be running (or at least enabled) before we reload it
    systemctl is-enabled nginx &>/dev/null \
        || log_warn "Nginx is not enabled - it will be started by this script."

    log_ok "All dependencies satisfied"
}

# =============================================================================
#  validate_repo_urls  - verify both remotes are reachable before cloning
#
#  Requires network access. Skipped automatically in --update mode when
#  the target directory already exists (git fetch will fail loudly anyway).
# =============================================================================
validate_repo_urls() {
    log_step "Validating repository URLs"

    # In update mode with existing checkouts the live fetch will fail loudly
    # if the remote is unreachable - skip the extra round-trip.
    if [[ "${UPDATE_MODE}" == "true" ]] \
        && [[ -d "${BACKEND_DIR}/.git" ]] \
        && [[ -d "${FRONTEND_DIR}/.git" ]]; then
        log_ok "Update mode + existing repos - skipping URL validation"
        return 0
    fi

    local -a repos=("Backend:${BACKEND_REPO_URL}" "Frontend:${FRONTEND_REPO_URL}")
    for entry in "${repos[@]}"; do
        local label="${entry%%:*}"
        local url="${entry#*:}"
        log_info "Checking ${label} remote: ${url} …"
        # GIT_TERMINAL_PROMPT=0 prevents interactive credential prompts
        if ! GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code "${url}" HEAD &>/dev/null; then
            die "${label} repository is not reachable: '${url}'. Verify the URL and your network / SSH credentials."
        fi
        log_ok "${label} remote reachable"
    done
}

# =============================================================================
#  create_system_user  - create a locked service account for the daemon
# =============================================================================
create_system_user() {
    log_step "System service account"

    # Ensure the group exists (needed when SERVICE_GROUP != SERVICE_USER)
    if ! getent group "${SERVICE_GROUP}" &>/dev/null; then
        groupadd --system "${SERVICE_GROUP}"
        log_ok "Created system group '${SERVICE_GROUP}'"
    fi

    if id -u "${SERVICE_USER}" &>/dev/null; then
        log_ok "User '${SERVICE_USER}' already exists - skipping"
        return 0
    fi

    useradd \
        --system \
        --no-create-home \
        --shell /usr/sbin/nologin \
        --gid "${SERVICE_GROUP}" \
        --comment "CarPC HMI service account" \
        "${SERVICE_USER}"

    log_ok "Created system user '${SERVICE_USER}'"
}

# =============================================================================
#  clone_or_update  - clone a repository or fetch/checkout in update mode
#
#  Arguments:
#    $1  label       - human-readable name for log output
#    $2  repo_url    - remote Git URL
#    $3  target_dir  - local checkout path
#    $4  branch      - branch name (used when $5 is empty)
#    $5  tag         - optional tag; takes precedence over branch when set
# =============================================================================
clone_or_update() {
    local label="$1"
    local repo_url="$2"
    local target_dir="$3"
    local branch="$4"
    local tag="${5:-}"

    if [[ -d "${target_dir}/.git" ]]; then
        if [[ "${UPDATE_MODE}" == "true" ]]; then
            log_info "Fetching latest ${label} refs…"
            git -C "${target_dir}" fetch --prune --tags origin
        else
            log_ok "${label} dir already exists - skipping clone (use --update to refresh)"
            return 0
        fi
    else
        log_info "Cloning ${label} from ${repo_url}…"
        mkdir -p "$(dirname "${target_dir}")"
        git clone --depth=50 "${repo_url}" "${target_dir}"
    fi

    if [[ -n "${tag}" ]]; then
        log_info "${label}: checking out tag '${tag}'…"
        git -C "${target_dir}" checkout "tags/${tag}" --detach
    else
        log_info "${label}: checking out branch '${branch}'…"
        git -C "${target_dir}" checkout "${branch}"
        # Only pull when not in detached HEAD mode
        git -C "${target_dir}" pull --ff-only origin "${branch}"
    fi

    local rev
    rev="$(git -C "${target_dir}" rev-parse --short HEAD)"
    log_ok "${label} ready at ${target_dir} (${rev})"
}

# =============================================================================
#  setup_python_venv  - create / upgrade venv and install requirements
# =============================================================================
setup_python_venv() {
    log_step "Python virtual environment"

    local req_file="${BACKEND_DIR}/requirements.txt"
    local pyproject_file="${BACKEND_DIR}/pyproject.toml"

    # At least one dependency manifest must exist
    [[ -f "${req_file}" || -f "${pyproject_file}" ]] \
        || die "Neither requirements.txt nor pyproject.toml found in ${BACKEND_DIR}. Is the backend repo correct?"

    if [[ ! -d "${VENV_DIR}" ]]; then
        log_info "Creating venv at ${VENV_DIR}…"
        python3 -m venv "${VENV_DIR}"
        log_ok "venv created"
    else
        log_ok "venv exists - will upgrade packages"
    fi

    log_info "Upgrading pip…"
    "${VENV_DIR}/bin/pip" install --upgrade pip

    if [[ -f "${req_file}" ]]; then
        log_info "Installing requirements from ${req_file}…"
        "${VENV_DIR}/bin/pip" install -r "${req_file}"
    else
        log_info "Installing from pyproject.toml…"
        "${VENV_DIR}/bin/pip" install "${BACKEND_DIR}"
    fi

    log_ok "Python dependencies installed"
}

# =============================================================================
#  set_permissions  - ownership and permission hardening
# =============================================================================
set_permissions() {
    log_step "File ownership and permissions"

    # Service user owns all of /opt/carpc
    chown -R "${SERVICE_USER}:${SERVICE_GROUP}" "${INSTALL_ROOT}"
    chmod -R 750 "${INSTALL_ROOT}"

    # Detect the Nginx worker user from the compiled-in config (falls back to www-data)
    local nginx_user
    nginx_user="$(nginx -T 2>/dev/null | awk '/^[[:space:]]*user[[:space:]]/{gsub(/;/,""); print $2; exit}')"
    nginx_user="${nginx_user:-www-data}"
    log_info "Nginx worker user detected: '${nginx_user}'"

    # Add nginx worker to the service group so it can traverse INSTALL_ROOT
    # (mode 750) to reach the frontend tree - more secure than world o+x.
    if getent passwd "${nginx_user}" &>/dev/null; then
        usermod -aG "${SERVICE_GROUP}" "${nginx_user}"
        log_ok "Added '${nginx_user}' to group '${SERVICE_GROUP}'"
    else
        log_warn "Nginx user '${nginx_user}' not found - using o+x fallback."
        chmod o+x "${INSTALL_ROOT}"
    fi

    # Nginx needs read access to the frontend static tree
    find "${FRONTEND_DIR}" -type d -exec chmod 755 {} +
    find "${FRONTEND_DIR}" -type f -exec chmod 644 {} +

    # Protect venv executables - use find to avoid nounset glob failures
    find "${VENV_DIR}/bin" -maxdepth 1 -type f -exec chmod 750 {} +

    log_ok "Permissions applied"
}

# =============================================================================
#  _render_template  - substitute ${VAR} placeholders in a template file
#
#  Arguments:
#    $1  src_template   - path to source template file
#    $2  dest_file      - destination path (written as root)
#    $3  var_list       - space-separated list of '${VAR}' tokens to replace
# =============================================================================
_render_template() {
    local src="$1"
    local dest="$2"
    local var_list="$3"

    [[ -f "${src}" ]] || die "Template not found: ${src}"

    # Write to a temp file first, then atomic-move to destination
    local tmp
    tmp="$(mktemp)"
    # Ensure temp file is cleaned up on any failure
    trap "rm -f '${tmp}'" EXIT
    envsubst "${var_list}" < "${src}" > "${tmp}"
    mv -f "${tmp}" "${dest}"
    trap - EXIT
    log_info "Written: ${dest}"
}

# =============================================================================
#  configure_nginx  - install rendered config and reload Nginx
# =============================================================================
configure_nginx() {
    log_step "Nginx configuration"

    # Export variables referenced in the template
    export BACKEND_HOST BACKEND_PORT FRONTEND_DIR NGINX_SERVER_NAME NGINX_HTTP_PORT

    _render_template \
        "${DEPLOY_DIR}/carpc-nginx.conf" \
        "${NGINX_CONF_DEST}" \
        '${BACKEND_HOST} ${BACKEND_PORT} ${FRONTEND_DIR} ${NGINX_SERVER_NAME} ${NGINX_HTTP_PORT}'

    # Remove the default placeholder site to avoid port conflicts
    if [[ -L /etc/nginx/sites-enabled/default ]]; then
        rm -f /etc/nginx/sites-enabled/default
        log_info "Removed default Nginx site"
    fi

    # Idempotent symlink: sites-available -> sites-enabled
    ln -sfn "${NGINX_CONF_DEST}" "${NGINX_CONF_LINK}"
    log_info "Symlink: ${NGINX_CONF_LINK} -> ${NGINX_CONF_DEST}"

    # Validate configuration before reloading
    nginx -t || die "Nginx config test failed - check the output above."

    systemctl enable --quiet nginx
    # Full restart (not reload) so nginx workers pick up the group membership
    # change applied by set_permissions() immediately.
    systemctl restart nginx

    log_ok "Nginx configured and started"
}

# =============================================================================
#  configure_systemd  - install rendered unit file and (re)start the service
# =============================================================================
configure_systemd() {
    log_step "Systemd service"

    # Export variables referenced in the template
    export SERVICE_USER SERVICE_GROUP BACKEND_DIR VENV_DIR \
           BACKEND_HOST BACKEND_PORT BACKEND_WORKERS

    _render_template \
        "${DEPLOY_DIR}/carpc-backend.service" \
        "${SYSTEMD_UNIT_DEST}" \
        '${SERVICE_USER} ${SERVICE_GROUP} ${BACKEND_DIR} ${VENV_DIR} ${BACKEND_HOST} ${BACKEND_PORT} ${BACKEND_WORKERS}'

    chmod 644 "${SYSTEMD_UNIT_DEST}"

    systemctl daemon-reload
    systemctl enable --quiet carpc-backend
    systemctl restart carpc-backend

    log_ok "carpc-backend.service enabled and started"
}

# =============================================================================
#  verify_services  - quick health probe after deployment
# =============================================================================
verify_services() {
    log_step "Service verification"

    # Give systemd a moment to settle
    sleep 3

    local all_ok=true

    if systemctl is-active --quiet carpc-backend; then
        log_ok "carpc-backend  ✓  active"
    else
        log_warn "carpc-backend is NOT active - inspect with:"
        log_warn "  journalctl -u carpc-backend -n 50 --no-pager"
        all_ok=false
    fi

    if systemctl is-active --quiet nginx; then
        log_ok "nginx          ✓  active"
    else
        log_warn "nginx is NOT active - inspect with:"
        log_warn "  journalctl -u nginx -n 50 --no-pager"
        all_ok=false
    fi

    # Optional HTTP health probe (requires curl)
    if command -v curl &>/dev/null && [[ "${all_ok}" == "true" ]]; then
        local health_url="http://127.0.0.1:${BACKEND_PORT}/api/health"
        log_info "HTTP probe: ${health_url} …"
        if curl --silent --fail --max-time 8 "${health_url}" &>/dev/null; then
            log_ok "Backend /api/health responded OK"
        else
            log_warn "/api/health did not respond yet - service may still be warming up."
            log_warn "Retry: curl -s http://127.0.0.1:${BACKEND_PORT}/api/health"
        fi
    fi

    if [[ "${all_ok}" != "true" ]]; then
        log_warn "Deployment completed but one or more services failed to start."
        log_warn "Review the logs above and restart manually when the issue is resolved."
        return 0
    fi
}

# =============================================================================
#  main  - orchestrate the full deployment sequence
# =============================================================================
main() {
    # Root check must be the very first action - mkdir on /var/log would
    # fail with a confusing "Permission denied" if run as non-root.
    [[ $EUID -eq 0 ]] || { printf "${RED}[ERROR]${NC} This script must be run as root (e.g. sudo ./install.sh)\n" >&2; exit 1; }

    # Redirect all output to both terminal and persistent log file
    mkdir -p "${LOG_DIR}"
    exec > >(tee -a "${LOG_FILE}") 2>&1

    printf "\n${BOLD}══════════════════════════════════════════════${NC}\n"
    printf "${BOLD}  CarPC HMI - Deployment Orchestrator${NC}\n"
    if [[ "${UPDATE_MODE}" == "true" ]]; then
        printf "${YELLOW}  Mode : UPDATE (pull latest + restart)${NC}\n"
    else
        printf "${GREEN}  Mode : FRESH INSTALL${NC}\n"
    fi
    printf "${BOLD}══════════════════════════════════════════════${NC}\n\n"

    load_config
    check_dependencies
    validate_repo_urls
    create_system_user

    log_step "Deploying source repositories"
    clone_or_update "Backend"  "${BACKEND_REPO_URL}"  "${BACKEND_DIR}"  "${BACKEND_BRANCH}"  "${BACKEND_TAG}"
    clone_or_update "Frontend" "${FRONTEND_REPO_URL}" "${FRONTEND_DIR}" "${FRONTEND_BRANCH}" "${FRONTEND_TAG}"

    setup_python_venv
    set_permissions
    configure_nginx
    configure_systemd
    verify_services

    printf "\n${BOLD}${GREEN}══════════════════════════════════════════════${NC}\n"
    printf "${GREEN}  Deployment complete!${NC}\n"
    printf "${GREEN}  Frontend : http://%s:%s/${NC}\n"  "${NGINX_SERVER_NAME}" "${NGINX_HTTP_PORT}"
    printf "${GREEN}  API      : http://%s:%s/api/${NC}\n" "${NGINX_SERVER_NAME}" "${NGINX_HTTP_PORT}"
    printf "${BOLD}${GREEN}══════════════════════════════════════════════${NC}\n\n"
}

main "$@"
