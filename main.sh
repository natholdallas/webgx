#! /usr/bin/env bash

# Requires bash 4.3+ (declare -A, local -n).
if [ "${BASH_VERSINFO[0]}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 3 ]; }; then
  echo "main.sh requires bash >= 4.3 (found $BASH_VERSION)" >&2
  exit 1
fi
cd -P "$(dirname "$0")" || exit 1

# ---- internal constants (not user configuration) ----
tmux_root=tasks         # tmux-mode root dir (relative to $HOME)
systemd_root=/srv/http  # systemd-mode root dir
sys=/etc/systemd/system # systemd unit dir
sudoers_name=webdeploy  # shared per-user sudoers file suffix (do not change)

# ---- user configuration ----
# ./deploy.conf holds host/domain data and is gitignored; assets/deploy.conf is
# the tracked template. Bootstrap commands (copyfile/init) may run on the
# template so a fresh clone can create its own deploy.conf; everything else
# refuses to run until copyfile has done so (checked in main()).
deploy_conf_from_template=false
if [ -f deploy.conf ]; then
  source ./deploy.conf
elif [ -f assets/deploy.conf ]; then
  source ./assets/deploy.conf
  deploy_conf_from_template=true
else
  echo "deploy.conf and assets/deploy.conf are both missing — restore assets/deploy.conf from git" >&2
  exit 1
fi
use_rsync="${USE_RSYNC:-$use_rsync}"

# ---- derived / runtime state (do not edit) ----
tmux_dir="$tmux_root/$pname"       # tmux deploy dir
systemd_dir="$systemd_root/$pname" # systemd deploy dir
tmp_dir=""                         # packaging temp dir (created on demand)
# Absolute remote binary paths, resolved once per target (sudoers needs exact
# paths). Filled by resolve_remote_bins.
remote_systemctl=""
remote_install=""
remote_journalctl=""
remote_nginx=""
remote_caddy=""
remote_mkdir=""
remote_cat=""
srv_name="" # selected server (set by select_server)
srv_user=""
srv_host=""
ssh_target=""               # ssh target
SUDO=""                     # remote command prefix (root skips sudo)
build_mode="build"          # build | deploy (drives placeholder-env strictness)
allow_placeholder_env=false # set by deploy allow-placeholder-env
current_cmd=""              # dispatched command (drives on_interrupt)

success() { echo -e "\033[0;32m[SUCCESS]\033[0m $1"; }
info() { echo -e "\033[1;36m[INFO]\033[0m $1"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $1"; }
error() { echo -e "\033[0;31m[ERROR]\033[0m $1"; }

# Quote one word for a POSIX shell. Used for data (paths, sudo rules) that has
# to survive the remote login shell before the remote interpreter sees it.
sh_quote() {
  local s=$1
  s=${s//\'/\'\\\'\'}
  printf "'%s'" "$s"
}

# Run a command on the remote host under POSIX sh. ssh hands its command string
# to the user's login shell (bash, zsh, fish, csh, ...), so bash-isms like
# `for ... do ... done` break when that shell is fish. Feeding the script to
# `sh -s` on stdin leaves the login shell parsing only the words `sh -s`.
remote() {
  # shellcheck disable=SC2029
  ssh "$ssh_target" sh -s <<<"$*"
}

# Same, for a bash script already piped on stdin: arguments become $1.., quoted
# so a non-POSIX login shell (fish) passes them through intact.
remote_bash() {
  local arg q=""
  for arg in "$@"; do q+="$(sh_quote "$arg") "; done
  # shellcheck disable=SC2029
  ssh "$ssh_target" "bash -s -- ${q% }"
}

remote_util() {
  local src="$1" target="$2"
  if [ -z "$target" ]; then
    error "remote_util: missing target directory (2nd arg required)."
    return 1
  fi
  if [ "$use_rsync" = true ]; then
    command -v rsync >/dev/null 2>&1 || {
      error "use_rsync=true but rsync is not installed locally"
      return 1
    }
    info "use rsync to sync files..."
    rsync -avP "$src" "$ssh_target:$target" || {
      error "rsync failed: $src -> $ssh_target:$target"
      return 1
    }
  else
    command -v scp >/dev/null 2>&1 || {
      error "use_rsync=false but scp is not installed locally"
      return 1
    }
    info "use scp to sync files..."
    scp "$src" "$ssh_target:$target" || {
      error "scp failed: $src -> $ssh_target:$target"
      return 1
    }
  fi
}

run_in_dir() {
  local dir="$1"
  shift
  if [ ! -d "$dir" ]; then
    error "Directory not found: $dir"
    return 1
  fi
  (cd "$dir" && "$@")
}

# Create the packaging temp dir on first use (usage/servers leave none behind).
ensure_tmp_dir() {
  [ -n "$tmp_dir" ] && return 0
  tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/${pname}.XXXXXX") || {
    error "cannot create temp dir"
    tmp_dir=""
    return 1
  }
}

# Select a target server from the servers[] registry (default: first entry).
select_server() {
  local name="${1:-${servers[0]%%|*}}" entry
  for entry in "${servers[@]}"; do
    IFS='|' read -r srv_name srv_user srv_host <<<"$entry"
    if [ "$srv_name" = "$name" ]; then
      ssh_target="$srv_user@$srv_host"
      SUDO=""
      [ "$srv_user" = "root" ] || SUDO="sudo" # root skips sudo, others use it
      info "Target server: $srv_name ($ssh_target)"
      return 0
    fi
  done
  local list=""
  for entry in "${servers[@]}"; do list+="${entry%%|*} "; done
  error "Unknown server '$name'. Available: $list"
  return 1
}

is_server() {
  local name="$1" entry
  for entry in "${servers[@]}"; do
    [ "${entry%%|*}" = "$name" ] && return 0
  done
  return 1
}

list() {
  local entry name path cmd out_dir srv_user srv_host
  info "Available servers (default: ${servers[0]%%|*}):"
  for entry in "${servers[@]}"; do
    IFS='|' read -r name srv_user srv_host <<<"$entry"
    echo "  $name  ($srv_user@$srv_host)"
  done
  info "Available apps:"
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    echo "  $name  (dir: $path, cmd: $cmd, out: $out_dir)"
  done
  info "Deploy mode: $deploy_mode (web server: $web_server, transfer: $use_rsync)"
  info "Domains:"
  local ep d shown=false
  while IFS= read -r ep; do
    d=$(domain_of "$ep")
    [ -n "$d" ] || continue
    echo "  $ep  ->  $d"
    shown=true
  done < <(endpoints)
  [ "$shown" = true ] || echo "  (none set in deploy.conf)"
}

# ---- local dev lifecycle ----
# Each repo owns one instance, recorded in the XDG cache file
# `${XDG_CACHE_HOME:-$HOME/.cache}/<pname>-dev-data-<repo-hash>`
# (outside the working tree; a legacy repo-local .dev.local is migrated on first use):
#   - a free port slot in 20000-29999 (api + one port per apps[] entry)
#   - a tmux session name derived from the repo path (${pname}-<hash>)
#   - the local conf.toml [app] port and [cors] dev origins are wired to it
# `dev` is idempotent: a healthy instance is reused; a stale state is cleaned;
# a foreign session/port owner is never killed or reused.
dev_state_file=""
dev_legacy_state_file=.dev.local
dev_swagger_path=/doc/api/v1
dev_api_health_path=/favicon.ico
dev_port_min=20000
dev_port_slots=625       # 625 * 16 = 10000: 20000..29999
dev_port_stride=16       # api + up to 15 apps
dev_max_apps=15
dev_ready_timeout=60
dev_lock_timeout=120
dev_created_session=""

dev_repo_hash() {
  printf '%s' "$PWD" | cksum | awk '{print $1}'
}

dev_session_name() {
  local hash
  hash=$(dev_repo_hash) || return 1
  printf '%s-%08d' "$pname" "$((hash % 100000000))"
}

dev_cache_base() {
  local base="${XDG_CACHE_HOME:-}"
  case "$base" in
  /*) ;;
  *) base="${HOME:+$HOME/.cache}" ;;
  esac
  if [ -z "$base" ]; then
    error "cannot resolve dev cache dir (set XDG_CACHE_HOME or HOME)"
    return 1
  fi
  printf '%s' "$base"
}

dev_state_path() {
  local base hash
  base=$(dev_cache_base) || return 1
  hash=$(dev_repo_hash) || return 1
  [ -n "$hash" ] || return 1
  printf '%s/%s-dev-data-%s' "$base" "$pname" "$hash"
}

dev_state_migrate_legacy() {
  [ -f "$dev_legacy_state_file" ] || return 0
  if [ -f "$dev_state_file" ]; then
    rm -f "$dev_legacy_state_file" || return 1
    return 0
  fi
  mkdir -p "$(dirname "$dev_state_file")" || {
    error "cannot create dev state directory: $(dirname "$dev_state_file")"
    return 1
  }
  if ! mv -f "$dev_legacy_state_file" "$dev_state_file"; then
    error "cannot migrate $dev_legacy_state_file to $dev_state_file"
    return 1
  fi
  info "Migrated dev state to $dev_state_file"
}

dev_runtime_dir() {
  local dir="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}"
  if [ -n "$dir" ] && [ -d "$dir" ] && [ -w "$dir" ]; then
    printf '%s' "$dir"
    return 0
  fi
  dir="${TMPDIR:-/tmp}"
  if [ -d "$dir" ] && [ -w "$dir" ]; then
    printf '%s' "$dir"
    return 0
  fi
  error "no writable runtime directory for dev locks (set TMPDIR or XDG_RUNTIME_DIR)"
  return 1
}

dev_require_common_tools() {
  local missing="" tool has_port=false
  for tool in tmux curl awk cksum cmp; do
    command -v "$tool" >/dev/null 2>&1 || missing+=" $tool"
  done
  for tool in ss lsof; do
    if command -v "$tool" >/dev/null 2>&1; then
      has_port=true
      break
    fi
  done
  [ "$has_port" = true ] || missing+=" ss/lsof"
  if [ -n "$missing" ]; then
    error "dev requires:$missing"
    return 1
  fi
  return 0
}

dev_require_flock() {
  command -v flock >/dev/null 2>&1 || {
    error "flock is required for local dev locks"
    return 1
  }
}

dev_require_start_tools() {
  local missing="" tool
  for tool in gowatch pnpm; do
    command -v "$tool" >/dev/null 2>&1 || missing+=" $tool"
  done
  if [ -n "$missing" ]; then
    error "dev start requires:$missing (run ./main.sh init)"
    return 1
  fi
  return 0
}

dev_port_in_use() {
  local port="$1" out
  if command -v ss >/dev/null 2>&1; then
    out=$(ss -ltnH "sport = :$port" 2>/dev/null) || return 2
    [ -n "$out" ]
    return
  fi
  command -v lsof >/dev/null 2>&1 || return 2
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

dev_listener_pids() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -ltnpH "sport = :$port" 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u
  else
    lsof -nP -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u
  fi
}

dev_pid_cwd() {
  local pid="$1"
  if [ -L "/proc/$pid/cwd" ]; then
    readlink "/proc/$pid/cwd" 2>/dev/null || true
    return 0
  fi
  if command -v lsof >/dev/null 2>&1; then
    lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | awk '/^n/ { print substr($0, 2); exit }'
  fi
  return 0
}

dev_path_in_root() {
  local path="$1" root="${2:-$PWD}"
  [ -n "$path" ] || return 1
  root="${root%/}"
  case "$path" in
  "$root" | "$root"/*) return 0 ;;
  *) return 1 ;;
  esac
}

dev_port_owned_by_root() {
  local port="$1" pid cwd pids rc
  dev_port_in_use "$port"
  rc=$?
  [ "$rc" -eq 0 ] || return 1
  pids=$(dev_listener_pids "$port") || pids=""
  [ -n "$pids" ] || return 1
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    [[ $pid =~ ^[0-9]+$ ]] || return 1
    cwd=$(dev_pid_cwd "$pid")
    [ -n "$cwd" ] || return 1
    dev_path_in_root "$cwd" || return 1
  done <<<"$pids"
  return 0
}

dev_http_ok() {
  curl -fsS --max-time 2 -o /dev/null "$1" >/dev/null 2>&1
}

dev_derive_ports() {
  local i=0 entry name port
  DEV_APP_NAMES=()
  DEV_APP_PORTS=()
  DEV_APP_URLS=()
  for entry in "${apps[@]}"; do
    IFS='|' read -r name _ _ _ <<<"$entry"
    port=$((DEV_API_PORT + 1 + i))
    DEV_APP_NAMES+=("$name")
    DEV_APP_PORTS+=("$port")
    DEV_APP_URLS+=("http://localhost:$port")
    i=$((i + 1))
  done
  DEV_API_URL="http://localhost:$DEV_API_PORT"
}

dev_state_load() {
  DEV_ROOT=""
  DEV_SESSION=""
  DEV_API_PORT=""
  DEV_API_URL=""
  DEV_APP_NAMES=()
  DEV_APP_PORTS=()
  DEV_APP_URLS=()
  DEV_STARTED_AT=""
  [ -f "$dev_state_file" ] || return 1
  # shellcheck disable=SC1090
  if ! source "$dev_state_file" 2>/dev/null; then return 1; fi
  [ "${DEV_ROOT:-}" = "$PWD" ] || return 1
  [ -n "${DEV_SESSION:-}" ] || return 1
  case "$DEV_SESSION" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  [[ ${DEV_API_PORT:-} =~ ^[0-9]+$ ]] || return 1
  [ "$DEV_API_PORT" -ge "$dev_port_min" ] && [ "$DEV_API_PORT" -le 29999 ] || return 1
  dev_derive_ports
  return 0
}

dev_state_save() {
  local tmp started name var port i
  mkdir -p "$(dirname "$dev_state_file")" || return 1
  tmp=$(mktemp "${dev_state_file}.XXXXXX") || return 1
  started=$(date '+%Y-%m-%dT%H:%M:%S%z')
  if ! {
    printf '# Generated by ./main.sh dev - local dev runtime state (safe to source).\n'
    printf 'DEV_ROOT=%q\n' "$PWD"
    printf 'DEV_SESSION=%q\n' "$DEV_SESSION"
    printf 'DEV_API_PORT=%q\n' "$DEV_API_PORT"
    printf 'DEV_API_URL=%q\n' "$DEV_API_URL"
    printf 'DEV_APP_NAMES=('
    for name in "${DEV_APP_NAMES[@]}"; do printf ' %q' "$name"; done
    printf ' )\n'
    printf 'DEV_APP_PORTS=('
    for port in "${DEV_APP_PORTS[@]}"; do printf ' %q' "$port"; done
    printf ' )\n'
    printf 'DEV_APP_URLS=('
    for name in "${DEV_APP_URLS[@]}"; do printf ' %q' "$name"; done
    printf ' )\n'
    for ((i = 0; i < ${#DEV_APP_NAMES[@]}; i++)); do
      name="${DEV_APP_NAMES[$i]}"
      var="${name^^}"
      var="${var//-/_}"
      if [[ $var =~ ^[A-Z][A-Z0-9_]*$ ]]; then
        printf 'DEV_%s_PORT=%q\n' "$var" "${DEV_APP_PORTS[$i]}"
        printf 'DEV_%s_URL=%q\n' "$var" "${DEV_APP_URLS[$i]}"
      fi
    done
    printf 'DEV_STARTED_AT=%q\n' "$started"
  } >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv -f "$tmp" "$dev_state_file"; then
    rm -f "$tmp"
    return 1
  fi
  DEV_STARTED_AT=$started
  return 0
}

dev_state_clear() {
  rm -f "$dev_state_file" "$dev_legacy_state_file"
}

dev_instance_healthy() {
  local i
  tmux has-session -t "=$DEV_SESSION" 2>/dev/null || return 1
  dev_port_owned_by_root "$DEV_API_PORT" || return 1
  if [ -n "$dev_api_health_path" ]; then
    dev_http_ok "$DEV_API_URL$dev_api_health_path" || return 1
  fi
  for ((i = 0; i < ${#DEV_APP_PORTS[@]}; i++)); do
    dev_port_owned_by_root "${DEV_APP_PORTS[$i]}" || return 1
    dev_http_ok "${DEV_APP_URLS[$i]}/" || return 1
  done
  return 0
}

dev_status_report() {
  local ok=true i label port url owned http
  if tmux has-session -t "=$DEV_SESSION" 2>/dev/null; then
    printf '  session %s: running\n' "$DEV_SESSION"
  else
    printf '  session %s: missing\n' "$DEV_SESSION"
    ok=false
  fi
  port=$DEV_API_PORT
  url="$DEV_API_URL$dev_api_health_path"
  owned=no
  http="not ready"
  if dev_port_owned_by_root "$port"; then owned=yes; fi
  if [ -z "$dev_api_health_path" ]; then
    http="n/a"
  elif dev_http_ok "$url"; then
    http=ready
  fi
  printf '  %-4s port %s  owner=%s  http=%s  %s\n' api "$port" "$owned" "$http" "$DEV_API_URL"
  if [ "$owned" != yes ]; then
    ok=false
  elif [ -n "$dev_api_health_path" ] && [ "$http" != ready ]; then
    ok=false
  fi
  for ((i = 0; i < ${#DEV_APP_NAMES[@]}; i++)); do
    label="${DEV_APP_NAMES[$i]}"
    port="${DEV_APP_PORTS[$i]}"
    url="${DEV_APP_URLS[$i]}/"
    owned=no
    http="not ready"
    if dev_port_owned_by_root "$port"; then owned=yes; fi
    if dev_http_ok "$url"; then http=ready; fi
    printf '  %-4s port %s  owner=%s  http=%s  %s\n' "$label" "$port" "$owned" "$http" "${DEV_APP_URLS[$i]}"
    if [ "$owned" != yes ] || [ "$http" != ready ]; then ok=false; fi
  done
  [ "$ok" = true ]
}

dev_print_urls() {
  local i
  printf '  api  %s  (swagger: %s%s)\n' "$DEV_API_URL" "$DEV_API_URL" "${dev_swagger_path:-/doc/api/v1}"
  for ((i = 0; i < ${#DEV_APP_NAMES[@]}; i++)); do
    printf '  %-4s %s\n' "${DEV_APP_NAMES[$i]}" "${DEV_APP_URLS[$i]}"
  done
  printf '  open ./main.sh dev open [api|%s]\n' "${DEV_APP_NAMES[*]}"
}

dev_print_pane_logs() {
  local session="$1" w=0 total
  total=$((${#DEV_APP_NAMES[@]} + 1))
  while [ "$w" -lt "$total" ]; do
    printf -- '--- pane %s ---\n' "$w" >&2
    tmux capture-pane -p -t "=$session:$w" -S -40 >&2 2>/dev/null || true
    w=$((w + 1))
  done
}

dev_kill_created_session() {
  [ -n "$dev_created_session" ] || return 0
  tmux kill-session -t "=$dev_created_session" 2>/dev/null || true
  dev_created_session=""
}

dev_session_owned_by_root() {
  local session="$1" pane cwd found=false
  tmux has-session -t "=$session" 2>/dev/null || return 1
  while IFS= read -r pane; do
    [ -n "$pane" ] || continue
    cwd=$(dev_pid_cwd "$pane")
    [ -n "$cwd" ] || return 1
    dev_path_in_root "$cwd" || return 1
    found=true
  done < <(tmux list-panes -s -t "=$session" -F '#{pane_pid}' 2>/dev/null)
  [ "$found" = true ]
}

dev_lock_repo() {
  dev_require_flock || return 1
  local runtime repo_hash lockpath
  runtime=$(dev_runtime_dir) || return 1
  repo_hash=$(dev_repo_hash) || return 1
  lockpath="$runtime/${pname}-dev-${repo_hash}.lock"
  if ! touch "$lockpath" 2>/dev/null; then
    error "cannot create dev repo lock: $lockpath"
    return 1
  fi
  exec 8>"$lockpath" || {
    error "cannot open dev repo lock: $lockpath"
    return 1
  }
  if ! flock -w "$dev_lock_timeout" 8; then
    exec 8>&-
    error "timed out waiting for the dev lock of this repo"
    return 1
  fi
  return 0
}

dev_unlock_repo() {
  exec 8>&- 2>/dev/null || true
}

dev_lock_global() {
  dev_require_flock || return 1
  local runtime lockpath
  runtime=$(dev_runtime_dir) || return 1
  lockpath="$runtime/dev-ports-${UID}.lock"
  if ! touch "$lockpath" 2>/dev/null; then
    error "cannot create global dev port lock: $lockpath"
    return 1
  fi
  exec 9>"$lockpath" || {
    error "cannot open global dev port lock: $lockpath"
    return 1
  }
  if ! flock -w "$dev_lock_timeout" 9; then
    exec 9>&-
    error "timed out waiting for another dev start to release the port lock"
    return 1
  fi
  return 0
}

dev_unlock_global() {
  exec 9>&- 2>/dev/null || true
}

dev_base_available() {
  local base="$1" count="$2" j port rc
  for ((j = 0; j < count; j++)); do
    port=$((base + j))
    dev_port_in_use "$port"
    rc=$?
    case "$rc" in
    0) return 1 ;;
    1) ;;
    *) return 2 ;;
    esac
  done
  return 0
}

dev_alloc_ports() {
  local preferred="${1:-}" count=$(( ${#apps[@]} + 1 ))
  local start_slot k slot candidate base="" rc i=0 entry name port
  if [ "${#apps[@]}" -gt "$dev_max_apps" ]; then
    error "dev supports at most $dev_max_apps apps per port slot (found ${#apps[@]})"
    return 1
  fi
  if [ -n "$preferred" ] && [[ $preferred =~ ^[0-9]+$ ]] &&
    [ "$preferred" -ge "$dev_port_min" ] && [ $((preferred + count - 1)) -le 29999 ]; then
    dev_base_available "$preferred" "$count"
    rc=$?
    case "$rc" in
    0) base=$preferred ;;
    1) ;;
    2)
      error "cannot inspect listening ports (ss/lsof failed)"
      return 1
      ;;
    esac
  fi
  if [ -z "$base" ]; then
    start_slot=$(dev_repo_hash) || return 1
    start_slot=$((start_slot % dev_port_slots))
    for ((k = 0; k < dev_port_slots; k++)); do
      slot=$(((start_slot + k) % dev_port_slots))
      candidate=$((dev_port_min + slot * dev_port_stride))
      dev_base_available "$candidate" "$count"
      rc=$?
      case "$rc" in
      0)
        base=$candidate
        break
        ;;
      1) ;;
      *)
        error "cannot inspect listening ports (ss/lsof failed)"
        return 1
        ;;
      esac
    done
  fi
  if [ -z "$base" ]; then
    error "no free dev port slot in 20000-29999 (need $count contiguous ports)"
    return 1
  fi
  DEV_API_PORT=$base
  DEV_API_URL="http://localhost:$base"
  DEV_APP_NAMES=()
  DEV_APP_PORTS=()
  DEV_APP_URLS=()
  for entry in "${apps[@]}"; do
    IFS='|' read -r name _ _ _ <<<"$entry"
    port=$((base + 1 + i))
    DEV_APP_NAMES+=("$name")
    DEV_APP_PORTS+=("$port")
    DEV_APP_URLS+=("http://localhost:$port")
    i=$((i + 1))
  done
  return 0
}

dev_patch_conf() {
  [ -f conf.toml ] || {
    error "conf.toml missing - run ./main.sh copyfile first"
    return 1
  }
  ensure_tmp_dir || return 1
  local origins="tauri://localhost http://tauri.localhost https://tauri.localhost" port tmp_conf
  for port in "${DEV_APP_PORTS[@]}"; do
    origins+=" http://localhost:$port http://127.0.0.1:$port"
  done
  if ! awk -v api_port="$DEV_API_PORT" -v origins="$origins" \
    -f assets/patch-dev-conf.awk conf.toml >"$tmp_dir/conf.toml.dev"; then
    error "conf.toml dev patch failed (see patch-dev-conf above); fix conf.toml"
    return 1
  fi
  if cmp -s conf.toml "$tmp_dir/conf.toml.dev"; then
    return 0
  fi
  tmp_conf="$PWD/.conf.toml.dev.$$"
  if ! cp -p conf.toml "$tmp_conf" || ! cp "$tmp_dir/conf.toml.dev" "$tmp_conf" || ! mv -f "$tmp_conf" conf.toml; then
    rm -f "$tmp_conf"
    error "cannot replace conf.toml with the dev-patched copy"
    return 1
  fi
  info "conf.toml patched for dev (port $DEV_API_PORT, cors.dev origins)"
  return 0
}

dev_ports_free() {
  local port rc
  for port in "$@"; do
    dev_port_in_use "$port"
    rc=$?
    if [ "$rc" -ne 1 ]; then return 1; fi
  done
  return 0
}

dev_wait_ports_free() {
  local timeout="$1" deadline
  shift
  deadline=$((SECONDS + timeout))
  while :; do
    if [ "$#" -eq 0 ] || dev_ports_free "$@"; then return 0; fi
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 1
  done
}

dev_terminate_owned_listeners() {
  local port pids pid cwd
  for port in "$@"; do
    pids=$(dev_listener_pids "$port") || pids=""
    [ -n "$pids" ] || continue
    while IFS= read -r pid; do
      [ -n "$pid" ] || continue
      cwd=$(dev_pid_cwd "$pid")
      [ -n "$cwd" ] || continue
      dev_path_in_root "$cwd" || continue
      kill "$pid" 2>/dev/null || true
    done <<<"$pids"
  done
}

dev_terminate_session() {
  local session="$1" ran=false
  shift
  if tmux has-session -t "=$session" 2>/dev/null; then
    tmux kill-session -t "=$session" || {
      error "failed to stop tmux session '$session'"
      return 1
    }
    info "Stopped tmux session: $session"
    ran=true
  fi
  if [ "$#" -eq 0 ]; then return 0; fi
  if [ "$ran" = true ]; then
    if ! dev_wait_ports_free 5 "$@"; then
      dev_terminate_owned_listeners "$@"
      if ! dev_wait_ports_free 3 "$@"; then
        warn "ports still listening after stopping $session: $*"
      fi
    fi
  else
    dev_terminate_owned_listeners "$@"
  fi
  return 0
}

dev_wait_ready() {
  local deadline
  deadline=$((SECONDS + dev_ready_timeout))
  while :; do
    tmux has-session -t "=$DEV_SESSION" 2>/dev/null || return 1
    if dev_instance_healthy; then return 0; fi
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 1
  done
}

dev_start_locked() {
  local preferred_base="${1:-}" summary i=0 entry name path session w=1 cmd
  dev_alloc_ports "$preferred_base" || return 1
  dev_patch_conf || return 1
  session=$(dev_session_name) || return 1
  DEV_SESSION=$session
  summary="api=$DEV_API_PORT"
  for ((i = 0; i < ${#DEV_APP_NAMES[@]}; i++)); do
    summary+=" ${DEV_APP_NAMES[$i]}=${DEV_APP_PORTS[$i]}"
  done
  info "Allocated dev ports: $summary"
  # Close the lock fds in the child: when no tmux server is running yet, the
  # client forks one, and an inherited lock fd would hold the locks forever.
  if ! tmux new-session -d -s "$session" -n "go" -c "$PWD" 8>&- 9>&-; then
    error "failed to create tmux session '$session'"
    return 1
  fi
  dev_created_session="$session"
  if ! tmux send-keys -t "=$session:0" 'gowatch -o bin/backend' C-m; then
    error "failed to start backend in tmux session '$session'"
    dev_print_pane_logs "$session"
    dev_kill_created_session
    return 1
  fi
  i=0
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path _ _ <<<"$entry"
    if ! tmux new-window -t "=$session:$w" -n "$name" -c "$PWD/$path"; then
      error "failed to create tmux window '$name' in session '$session'"
      dev_print_pane_logs "$session"
      dev_kill_created_session
      return 1
    fi
    cmd="env PORT=${DEV_APP_PORTS[$i]} NUXT_PUBLIC_API_BASE=http://localhost:$DEV_API_PORT pnpm dev"
    if ! tmux send-keys -t "=$session:$w" "$cmd" C-m; then
      error "failed to start app '$name' in session '$session'"
      dev_print_pane_logs "$session"
      dev_kill_created_session
      return 1
    fi
    i=$((i + 1))
    w=$((w + 1))
  done
  info "Waiting for dev services (backend + ${#apps[@]} apps) to become ready..."
  if ! dev_wait_ready; then
    error "dev environment did not become ready within ${dev_ready_timeout}s"
    dev_status_report || true
    dev_print_pane_logs "$session"
    dev_kill_created_session
    return 1
  fi
  if ! dev_state_save; then
    error "failed to write $dev_state_file"
    dev_kill_created_session
    return 1
  fi
  dev_created_session=""
  success "Dev environment ready in tmux session: $session"
  dev_print_urls
  return 0
}

dev_ensure_locked() {
  local preferred_base="${1:-}" own_session
  if [ -f "$dev_state_file" ]; then
    if dev_state_load; then
      if dev_instance_healthy; then
        info "Dev instance already running in tmux session: $DEV_SESSION"
        dev_print_urls
        return 0
      fi
      if tmux has-session -t "=$DEV_SESSION" 2>/dev/null; then
        warn "Dev session $DEV_SESSION exists but is not healthy:"
        dev_status_report || true
        error "Refusing to start a duplicate; run ./main.sh dev restart to recreate it."
        return 1
      fi
      warn "Removing stale dev state (session $DEV_SESSION is gone)."
      dev_state_clear
    else
      own_session=$(dev_session_name) || own_session=""
      if [ -n "$own_session" ] && tmux has-session -t "=$own_session" 2>/dev/null &&
        dev_session_owned_by_root "$own_session"; then
        error "Found unmanaged dev session '$own_session' for this repo with invalid state; run ./main.sh dev stop first."
        return 1
      fi
      warn "Ignoring invalid dev state file: $dev_state_file"
      dev_state_clear
    fi
  fi
  if tmux has-session -t "=$pname" 2>/dev/null; then
    if dev_session_owned_by_root "$pname"; then
      error "Legacy dev session '$pname' belongs to this repo; run ./main.sh dev restart to migrate or ./main.sh dev stop first."
      return 1
    fi
    info "Ignoring tmux session '$pname' owned by another repo."
  fi
  dev_require_start_tools || return 1
  [ -f conf.toml ] || {
    error "conf.toml missing - run ./main.sh copyfile first"
    return 1
  }
  dev_lock_global || return 1
  local rc=0
  dev_start_locked "$preferred_base" || rc=$?
  dev_unlock_global
  return "$rc"
}

dev_ensure() {
  dev_lock_repo || return 1
  local rc=0
  dev_ensure_locked || rc=$?
  dev_unlock_repo
  return "$rc"
}

dev_cmd_status() {
  if dev_state_load; then
    if ! tmux has-session -t "=$DEV_SESSION" 2>/dev/null; then
      warn "dev state exists but tmux session '$DEV_SESSION' is not running (stale)."
      printf '  Run ./main.sh dev to start a new instance, or ./main.sh dev stop to clear the state.\n'
      return 2
    fi
    printf 'Dev state: %s\n' "$dev_state_file"
    if [ -n "${DEV_STARTED_AT:-}" ]; then printf '  started %s\n' "$DEV_STARTED_AT"; fi
    if dev_status_report; then
      return 0
    fi
    printf '  Run ./main.sh dev restart to recreate the instance.\n'
    return 1
  fi
  if [ -f "$dev_state_file" ]; then
    warn "Ignoring invalid dev state file: $dev_state_file"
  fi
  if tmux has-session -t "=$pname" 2>/dev/null; then
    if dev_session_owned_by_root "$pname"; then
      warn "Legacy dev tmux session '$pname' belongs to this repo (unmanaged)."
      printf '  Run ./main.sh dev restart to migrate, or ./main.sh dev stop to stop it.\n'
      return 1
    fi
    info "tmux session '$pname' belongs to another repo; ignored."
  fi
  info "No dev instance for this repo."
  return 2
}

dev_cmd_stop() {
  dev_require_flock || return 1
  dev_lock_repo || return 1
  local rc=0 own_session ports=()
  if dev_state_load; then
    ports=("$DEV_API_PORT" "${DEV_APP_PORTS[@]}")
    dev_terminate_session "$DEV_SESSION" "${ports[@]}" || rc=$?
    if [ "$rc" -eq 0 ]; then
      dev_state_clear
      info "Dev state cleared."
    fi
  elif [ -f "$dev_state_file" ]; then
    warn "Ignoring invalid dev state file: $dev_state_file"
    own_session=$(dev_session_name) || own_session=""
    if [ -n "$own_session" ] && tmux has-session -t "=$own_session" 2>/dev/null; then
      if dev_session_owned_by_root "$own_session"; then
        dev_terminate_session "$own_session" || rc=$?
      else
        warn "tmux session '$own_session' belongs to another repo; not touching it."
      fi
    fi
    if [ "$rc" -eq 0 ]; then dev_state_clear; fi
  fi
  if tmux has-session -t "=$pname" 2>/dev/null; then
    if dev_session_owned_by_root "$pname"; then
      warn "Stopping legacy tmux session: $pname"
      tmux kill-session -t "=$pname" || rc=$?
    else
      warn "tmux session '$pname' belongs to another repo; not touching it."
    fi
  fi
  dev_unlock_repo
  if [ "$rc" -eq 0 ]; then
    info "Dev stopped for this repo."
  fi
  return "$rc"
}

dev_cmd_restart() {
  dev_require_flock || return 1
  dev_require_start_tools || return 1
  [ -f conf.toml ] || {
    error "conf.toml missing - run ./main.sh copyfile first"
    return 1
  }
  dev_lock_repo || return 1
  local rc=0 preferred_base="" own_session ports=()
  if dev_state_load; then
    preferred_base="$DEV_API_PORT"
    ports=("$DEV_API_PORT" "${DEV_APP_PORTS[@]}")
    dev_terminate_session "$DEV_SESSION" "${ports[@]}" || rc=$?
    if [ "$rc" -eq 0 ]; then
      dev_state_clear
    fi
  elif [ -f "$dev_state_file" ]; then
    warn "Ignoring invalid dev state file: $dev_state_file"
    own_session=$(dev_session_name) || own_session=""
    if [ -n "$own_session" ] && tmux has-session -t "=$own_session" 2>/dev/null; then
      if dev_session_owned_by_root "$own_session"; then
        dev_terminate_session "$own_session" || rc=$?
      else
        warn "tmux session '$own_session' belongs to another repo; not touching it."
      fi
    fi
    if [ "$rc" -eq 0 ]; then dev_state_clear; fi
  fi
  if [ "$rc" -eq 0 ] && tmux has-session -t "=$pname" 2>/dev/null; then
    if dev_session_owned_by_root "$pname"; then
      info "Stopping legacy tmux session: $pname"
      tmux kill-session -t "=$pname" || rc=$?
    else
      warn "tmux session '$pname' belongs to another repo; not touching it."
    fi
  fi
  if [ "$rc" -eq 0 ]; then
    dev_ensure_locked "$preferred_base" || rc=$?
  fi
  dev_unlock_repo
  return "$rc"
}

dev_resolve_url() {
  local target="$1" allow_api="${2:-false}" i chosen="" names
  if [ "$allow_api" = true ] && [ "$target" = api ]; then
    printf '%s%s' "$DEV_API_URL" "${dev_swagger_path:-/doc/api/v1}"
    return 0
  fi
  if [ -z "$target" ]; then
    target=usr
    for ((i = 0; i < ${#DEV_APP_NAMES[@]}; i++)); do
      if [ "${DEV_APP_NAMES[$i]}" = usr ]; then
        chosen=$i
        break
      fi
    done
    if [ -z "$chosen" ]; then
      chosen=0
    fi
  else
    for ((i = 0; i < ${#DEV_APP_NAMES[@]}; i++)); do
      if [ "${DEV_APP_NAMES[$i]}" = "$target" ]; then
        chosen=$i
        break
      fi
    done
  fi
  if [ -z "$chosen" ]; then
    names="${DEV_APP_NAMES[*]}"
    if [ "$allow_api" = true ]; then
      error "Unknown dev target '$target' (expected api or one of: $names)"
    else
      error "Unknown app '$target' (expected one of: $names)"
    fi
    return 1
  fi
  printf '%s' "${DEV_APP_URLS[$chosen]}"
  return 0
}

dev_open_url() {
  local url="$1"
  if [ -n "${BROWSER:-}" ] && command -v "${BROWSER%% *}" >/dev/null 2>&1; then
    "$BROWSER" "$url" >/dev/null 2>&1 &
    return 0
  fi
  if command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$url" >/dev/null 2>&1 &
    return 0
  fi
  if [ "$(uname -s)" = Darwin ] && command -v open >/dev/null 2>&1; then
    open "$url" >/dev/null 2>&1 &
    return 0
  fi
  info "No browser opener found; open this URL manually: $url"
  return 0
}

dev_cmd_open() {
  local target="${1:-}" url i
  if ! dev_state_load || ! dev_instance_healthy; then
    dev_ensure || return 1
    dev_state_load || {
      error "dev state missing after start"
      return 1
    }
  fi
  if [ -z "$target" ]; then
    for ((i = 0; i < ${#DEV_APP_NAMES[@]}; i++)); do
      info "Opening ${DEV_APP_NAMES[$i]}: ${DEV_APP_URLS[$i]}"
      dev_open_url "${DEV_APP_URLS[$i]}"
    done
    return 0
  fi
  url=$(dev_resolve_url "$target" true) || return 1
  info "Opening: $url"
  dev_open_url "$url"
  return 0
}

dev_cmd_tauri() {
  local target="${1:-usr}" url cfg name app_path idx="" i
  if ! dev_state_load || ! dev_instance_healthy; then
    dev_ensure || return 1
    dev_state_load || {
      error "dev state missing after start"
      return 1
    }
  fi
  url=$(dev_resolve_url "$target" false) || return 1
  for ((i = 0; i < ${#DEV_APP_NAMES[@]}; i++)); do
    if [ "${DEV_APP_NAMES[$i]}" = "$target" ]; then
      idx=$i
      break
    fi
  done
  [ -n "$idx" ] || {
    error "Unknown app '$target' (expected one of: ${DEV_APP_NAMES[*]})"
    return 1
  }
  IFS='|' read -r name app_path _ _ <<<"${apps[$idx]}"
  [ -d "$app_path/src-tauri" ] || {
    error "app '$target' has no src-tauri directory ($app_path/src-tauri)"
    return 1
  }
  command -v pnpm >/dev/null 2>&1 || {
    error "pnpm is required for ./main.sh dev tauri"
    return 1
  }
  cfg=$(printf '{"build":{"devUrl":"%s","beforeDevCommand":null}}' "$url")
  info "Attaching Tauri ($name) to the running dev server: $url"
  (cd "$app_path" && pnpm exec tauri dev --config "$cfg") || return 1
  return 0
}

dev() {
  current_cmd=dev
  dev_created_session=""
  local sub="${2:-}"
  case "$sub" in
  "" | status | stop | restart | open | tauri) ;;
  *)
    error "Unknown dev command '$sub' (expected: status|stop|restart|open|tauri)"
    return 1
    ;;
  esac
  dev_state_file=$(dev_state_path) || return 1
  dev_state_migrate_legacy || return 1
  dev_require_common_tools || return 1
  case "$sub" in
  "") dev_ensure ;;
  status) dev_cmd_status ;;
  stop) dev_cmd_stop ;;
  restart) dev_cmd_restart ;;
  open) dev_cmd_open "${3:-}" ;;
  tauri) dev_cmd_tauri "${3:-usr}" ;;
  esac
}

# Generate docs/swagger.json (+ docs/docs.go) from the swag annotations.
gen_swagger() {
  command -v swag >/dev/null 2>&1 || {
    error "swag not installed — run ./main.sh init"
    return 1
  }
  swag fmt >/dev/null || warn "swag fmt failed (continuing)"
  # --parseDependency walks the whole dependency graph, so swag also evaluates
  # consts from the Go standard library. Go 1.27 declares runtime/mprof.go's
  # mProfCycleWrap with a variable-length array that swag cannot fold, printing
  # one `failed to evaluate const` line on every run. The generated doc is
  # unaffected (verified: swagger.json is byte-identical with or without the
  # line), so drop only that known-harmless line and keep every other swag
  # diagnostic. swag's logger writes to stdout, hence the pipe; PIPESTATUS[0]
  # keeps swag's own exit status instead of grep's (grep exits 1 when it
  # filters out everything).
  swag init --parseDependency --parseInternal |
    grep -v 'failed to evaluate const mProfCycleWrap'
  local rc=${PIPESTATUS[0]}
  if [ "$rc" -ne 0 ]; then
    error "swag init failed"
    return 1
  fi
}

# Regenerate the shared typed SDK (web/packages/sdk/src/{usr,adm}).
# `alova gen -f` rewrites every artifact on each run and the facade/entry points
# are emitted by our own plugins, so a stale generated file cannot survive here.
gen_sdk() {
  run_in_dir web pnpm gen:api || {
    error "SDK generation failed"
    return 1
  }
  # Every app in apps[] must have produced its generated entry points.
  local entry name path cmd out_dir f missing=0
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    for f in "web/packages/sdk/src/$name/api.ts" "web/packages/sdk/src/$name/index.ts"; do
      if [ ! -f "$f" ]; then
        error "SDK generation produced no $f"
        missing=1
      fi
    done
  done
  return $missing
}

# Build backend + SDK (server-independent). Run once per deploy.
#
# docs/ is gitignored, and internal/srv/swg imports package docs, so a clean
# clone cannot compile until `swag init` has run. Swagger (and therefore the SDK)
# is generated first, then `go build` and `pnpm gen:api` run in parallel.
build_core() {
  info "Building backend & SDK"
  if command -v swag >/dev/null 2>&1; then
    gen_swagger || return 1
  elif [ -f docs/docs.go ]; then
    warn "swag not installed, reusing existing docs/ (may be stale)."
  else
    error "docs/docs.go missing and swag is not installed — run ./main.sh init."
    return 1
  fi

  mkdir -p bin
  local rc=0 p1
  go build -o bin/backend &
  p1=$!
  gen_sdk || rc=1
  wait "$p1" || rc=1
  return $rc
}

# Read `<VAR>=` from an app's .env.production (last occurrence, no quote support).
# usage: file_env <app dir> <VAR>
file_env() {
  local f="$1/.env.production" line
  [ -f "$f" ] || return 0
  line=$(grep -E "^${2}=" "$f" | tail -1) || true
  [ -n "$line" ] && printf '%s' "${line#*=}"
  return 0
}

# Print the value of VAR from a NAME=value array; fails when absent.
# usage: env_value <VAR> <array name>
env_value() {
  local var="$1" v
  local -n _a="$2"
  for v in "${_a[@]}"; do
    [ "${v%%=*}" = "$var" ] && {
      printf '%s' "${v#*=}"
      return 0
    }
  done
  return 1
}

# Collect an app's build-time env: explicit app_env entries for the selected
# server first, then the auto-derived NUXT_PUBLIC_* values (explicit wins).
# usage: app_envs <app> <array name>
app_envs() {
  local app="$1" k
  local -n _out="$2"
  _out=()
  for k in "${!app_env[@]}"; do
    [[ "$k" == "$srv_name:$app:"* ]] && _out+=("${k#"$srv_name:$app:"}=${app_env[$k]}")
  done
  auto_envs "$app" "$2"
}

# Guard against shipping a bundle that points at a placeholder origin.
#
# When domain_api / domain_usr / domain_adm are empty and no app_env override
# exists, the build falls back to .env.production, which ships localhost /
# example.com. `deploy` refuses such a bundle unless the operator opts out with
# allow-placeholder-env; `build` only warns.
# usage: check_public_env <app> <build|deploy> <api_base> <site_url>
check_public_env() {
  local app="$1" mode="$2" base="$3" site="$4" bad=0
  [ "$base" = "same-origin" ] || case "$base" in
  "" | *localhost* | *127.0.0.1* | *example.com* | *example.org* | *example.net*) bad=1 ;;
  esac
  case "$site" in
  "" | *localhost* | *127.0.0.1* | *example.com* | *example.org* | *example.net*) bad=2 ;;
  esac
  [ $bad -eq 0 ] && return 0
  local msg
  if [ $bad -eq 1 ]; then
    msg="app '$app' would ship NUXT_PUBLIC_API_BASE='${base:-<unset>}'"
  else
    msg="app '$app' would ship NUXT_PUBLIC_SITE_URL='${site:-<unset>}'"
  fi
  if [ "$mode" = "deploy" ] && [ "$allow_placeholder_env" != true ]; then
    error "$msg"
    printf '  Fix it in one of these ways:\n' >&2
    printf '    1. set domain_api / domain_usr / domain_adm in deploy.conf\n' >&2
    printf '    2. add app_env["%s:%s:VARNAME"]=https://your-domain in deploy.conf\n' "$srv_name" "$app" >&2
    printf '    3. use NUXT_PUBLIC_API_BASE=same-origin when frontend and API share a host\n' >&2
    printf '  Or re-run with allow-placeholder-env to deploy anyway.\n' >&2
    return 1
  fi
  warn "$msg — fine for local dev, not for production."
  return 0
}

# Build every app in parallel, exporting the selected server's env overrides.
# The marker written next to each build records what the bundle was built for,
# so skip-build can refuse an artifact that no longer matches the target.
build_front() {
  info "Building frontends for $srv_name ..."
  local entry name path cmd out_dir
  local -a cmd_args=() pids=() names=() paths=() outs=() api_vals=() site_vals=()
  local rc=0 p i api site

  # phase 1: resolve + validate every app before starting any build
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    [ -d "$path" ] || {
      error "App directory not found: $path"
      return 1
    }
    local -a envs=()
    app_envs "$name" envs
    api=$(env_value NUXT_PUBLIC_API_BASE envs || file_env "$path" NUXT_PUBLIC_API_BASE)
    site=$(env_value NUXT_PUBLIC_SITE_URL envs || file_env "$path" NUXT_PUBLIC_SITE_URL)
    check_public_env "$name" "$build_mode" "$api" "$site" || return 1
    names+=("$name")
    paths+=("$path")
    outs+=("$out_dir")
    api_vals+=("$api")
    site_vals+=("$site")
  done

  # phase 2: build; `same-origin` is a main.sh keyword, not a URL
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    local -a envs=()
    app_envs "$name" envs
    for i in "${!envs[@]}"; do
      [ "${envs[$i]}" = "NUXT_PUBLIC_API_BASE=same-origin" ] && envs[i]="NUXT_PUBLIC_API_BASE="
    done
    read -ra cmd_args <<<"$cmd"
    info "  building $name ($path)"
    if [ ${#envs[@]} -gt 0 ]; then
      (cd "$path" && env "${envs[@]}" "${cmd_args[@]}") &
    else
      (cd "$path" && "${cmd_args[@]}") &
    fi
    pids+=($!)
  done
  for p in "${pids[@]}"; do wait "$p" || rc=1; done
  [ $rc -eq 0 ] || return $rc

  # phase 3: verify the output exists, then record what it was built for
  for i in "${!names[@]}"; do
    if [ ! -f "${paths[$i]}/${outs[$i]}/public/index.html" ]; then
      error "${names[$i]} build produced no ${paths[$i]}/${outs[$i]}/public/index.html"
      return 1
    fi
    printf 'server=%s\nNUXT_PUBLIC_API_BASE=%s\nNUXT_PUBLIC_SITE_URL=%s\n' \
      "$srv_name" "${api_vals[$i]}" "${site_vals[$i]}" >"${paths[$i]}/${outs[$i]}/.built-for" || return 1
  done
  return 0
}

# Backend + SDK, then frontends for the selected server.
#
# These run in sequence, not in parallel: `pnpm generate` imports the generated
# SDK, so building the frontends while gen:api rewrites app/lib/sdk races and can
# fail or bake in a half-written SDK.
build() {
  select_server "${2:-}" || return 1
  build_core || return 1
  build_front
}

deploy() {
  local skip_build=false force_service=false arg
  build_mode="deploy"
  for arg in "$@"; do
    case "$arg" in
    skip-build) skip_build=true ;;
    allow-placeholder-env) allow_placeholder_env=true ;;
    force-service)
      if [ "$deploy_mode" != "systemctl" ]; then
        warn "force-service only applies in deploy_mode=systemctl, ignored"
      else
        force_service=true
      fi
      ;;
    -*)
      error "Unknown deploy option: $arg (use skip-build, force-service, allow-placeholder-env)"
      usage >&2
      return 1
      ;;
    *)
      # A stray positional used to be ignored, so `deploy prod` shipped to every
      # server in servers[] instead of the one the operator named.
      error "Unexpected deploy argument: $arg (deploy ships to every server in servers[]; use ./main.sh build [server])"
      return 1
      ;;
    esac
  done

  # backend + SDK are built only once, they are server-independent
  if [ "$skip_build" = false ]; then
    build_core || {
      error "Backend build failed, aborting deploy."
      return 1
    }
  fi

  # deploy to every server in servers[] sequentially (frontends rebuilt per-server env)
  local rc=0 entry
  for entry in "${servers[@]}"; do
    select_server "${entry%%|*}" || {
      rc=1
      continue
    }
    local server_rc=0
    case "$deploy_mode" in
    tmux) deploy_tmux "$skip_build" || server_rc=1 ;;
    systemctl) deploy_systemctl "$skip_build" "$force_service" || server_rc=1 ;;
    *) error "Unknown deploy_mode '$deploy_mode' (tmux|systemctl)" && return 1 ;;
    esac
    # Web-server config is installed by the deploy functions themselves, before
    # the backend is restarted; a failed server never reaches that point.
    [ $server_rc -eq 0 ] || rc=1
  done
  [ $rc -eq 0 ] && success "Deployed to all servers."
  return $rc
}

# Refuse to reuse artifacts that were built for a different server or a
# different API/site origin. Runs only with skip-build, where nothing else
# re-checks the placeholder guard.
check_build_marker() {
  local entry name path cmd out_dir api site built_server="" built_api="" built_site="" k v rc=0
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    local marker="$path/$out_dir/.built-for"
    if [ ! -f "$marker" ]; then
      error "$name artifacts have no build marker (never built via main.sh); rebuild without skip-build"
      rc=1
      continue
    fi
    built_server=""
    built_api=""
    built_site=""
    while IFS='=' read -r k v; do
      case "$k" in
      server) built_server="$v" ;;
      NUXT_PUBLIC_API_BASE) built_api="$v" ;;
      NUXT_PUBLIC_SITE_URL) built_site="$v" ;;
      esac
    done <"$marker"
    local -a envs=()
    app_envs "$name" envs
    api=$(env_value NUXT_PUBLIC_API_BASE envs || file_env "$path" NUXT_PUBLIC_API_BASE)
    site=$(env_value NUXT_PUBLIC_SITE_URL envs || file_env "$path" NUXT_PUBLIC_SITE_URL)
    if [ "$built_server" != "$srv_name" ]; then
      error "$name artifacts were built for '$built_server', target is '$srv_name'"
      rc=1
    fi
    if [ "$built_api" != "$api" ] || [ "$built_site" != "$site" ]; then
      error "$name artifacts were built with API='$built_api' site='$built_site'; current config wants API='$api' site='$site'"
      rc=1
    fi
    check_public_env "$name" deploy "$api" "$site" || rc=1
  done
  return $rc
}

# Prepare build artifacts and zip them for deployment.
prepare_deploy() {
  local skip_build="$1"
  if [ "$skip_build" = false ]; then
    build_front || {
      error "Frontend build failed, aborting deploy."
      return 1
    }
  else
    check_build_marker
  fi
  [ -f bin/backend ] || {
    error "bin/backend missing — run ./main.sh build"
    return 1
  }
  command -v zip >/dev/null 2>&1 || {
    error "zip not installed"
    return 1
  }

  local -a files=(bin/backend)
  local entry name path cmd out_dir site_d
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    [ -e "$path/$out_dir" ] || {
      error "Missing build artifact: $path/$out_dir"
      return 1
    }
    if [ "$web_server" != none ]; then
      site_d=$(domain_of "$name") || site_d=""
      if [ -n "$site_d" ] && [ ! -d "$path/$out_dir/public" ]; then
        error "app '$name' has domain '$site_d' but $path/$out_dir/public is missing (not an SSG build?)"
        return 1
      fi
    fi
    files+=("$path/$out_dir")
  done

  # package
  ensure_tmp_dir || return 1
  rm -f "$tmp_dir/web.zip"
  info "Packaging..."
  zip -r "$tmp_dir/web.zip" "${files[@]}" || {
    error "Packaging failed, aborting deploy."
    return 1
  }
}

deploy_tmux() {
  local skip_build="$1"
  prepare_deploy "$skip_build" || return 1
  # remote
  remote "mkdir -p $tmux_dir" || return 1
  sync_conf_if_missing "$tmux_dir" || return 1
  remote_util "$tmp_dir/web.zip" "$tmux_dir" || return 1
  rm -f "$tmp_dir/web.zip"
  # web config goes in before the backend restarts, so the process never comes
  # up behind a site config that still points at the old tree
  install_webconf || return 1
  patch_conf_toml || return 1

  # remote shell
  info "Restarting remote service..."
  remote_bash "$tmux_dir" "$pname" <<'EOF' || return 1
        set -e
        REMOTE_DIR="$1"
        REMOTE_PNAME="$2"
        cd "$REMOTE_DIR" || { echo "Directory not found" >&2; exit 1; }
        command -v unzip >/dev/null 2>&1 || { echo "unzip missing on remote" >&2; exit 1; }
        unzip -tq web.zip >/dev/null || { echo "web.zip is corrupt" >&2; exit 1; }
        tmux kill-session -t "$REMOTE_PNAME" 2>/dev/null || true
        tmux new-session -d -s "$REMOTE_PNAME" -n "server"
        tmux new-window -t "$REMOTE_PNAME:1" -n "panel"
        tmux send-keys -t "$REMOTE_PNAME:0" "unzip -qo web.zip && rm web.zip && chmod +x ./bin/backend && ./bin/backend" C-m
EOF
  # The tmux session exists as soon as send-keys returns, so poll for the
  # process itself; a crash-on-start would otherwise be reported as success.
  if remote "command -v pgrep >/dev/null 2>&1"; then
    local up=false
    for _ in $(seq 1 15); do
      if remote "pgrep -f '$tmux_dir/bin/backend' >/dev/null 2>&1"; then
        up=true
        break
      fi
      sleep 1
    done
    if [ "$up" != true ]; then
      error "backend process did not appear in tmux session $pname"
      return 1
    fi
  else
    warn "pgrep missing on remote, skipping the backend process check."
  fi
  info "Tmux deployment successful."
}

# The deploy dir holds conf.toml (secrets) and the built static tree. A web
# server on the same host must traverse it to serve /public and /media, so it
# stays 0755 when web_server != none; without a web server nothing outside the
# service needs access, so it is 0750.
tighten_deploy_dir() {
  local d="$1" mode=0755
  [ "$web_server" = "none" ] && mode=0750
  remote "chmod $mode $d" || return 1
}

sync_conf_if_missing() {
  local remote_dir="$1"
  if ! remote "test -f $remote_dir/conf.toml"; then
    [ -f conf.server.toml ] || {
      error "No remote conf.toml and no local conf.server.toml — run ./main.sh copyfile and fill it in."
      return 1
    }
    info "No remote conf.toml, syncing conf.server.toml..."
    remote_util conf.server.toml "$remote_dir/conf.toml" || return 1
    # conf.toml holds the JWT secrets: it is never world-readable.
    remote "chmod 600 $remote_dir/conf.toml" || return 1
  else
    info "Remote conf.toml exists, skipping sync to avoid overwrite."
  fi
  tighten_deploy_dir "$remote_dir"
}

# Resolve the absolute paths of the privileged binaries on the remote host.
# sudoers entries must be exact paths, and nginx/caddy live under different
# prefixes across distributions, so nothing here is hard-coded.
resolve_remote_bins() {
  [ -n "$remote_systemctl" ] && return 0
  local resolved n p
  # Single quotes are intentional: the loop must expand on the remote host.
  # shellcheck disable=SC2016
  resolved=$(remote 'for b in systemctl install journalctl nginx caddy mkdir cat; do printf "%s=%s\n" "$b" "$(command -v "$b" 2>/dev/null)"; done') || return 1
  while IFS='=' read -r n p; do
    case "$n" in
    systemctl) remote_systemctl="$p" ;;
    install) remote_install="$p" ;;
    journalctl) remote_journalctl="$p" ;;
    nginx) remote_nginx="$p" ;;
    caddy) remote_caddy="$p" ;;
    mkdir) remote_mkdir="$p" ;;
    cat) remote_cat="$p" ;;
    esac
  done <<<"$resolved"
  [ -n "$remote_systemctl" ] && [ -n "$remote_install" ] && [ -n "$remote_cat" ] || {
    error "cannot resolve systemctl/install/cat on $ssh_target"
    return 1
  }
  return 0
}

# Ensure remote has limited passwordless sudo for the commands this deploy needs.
# All projects on the same server share one file: /etc/sudoers.d/<user>-<sudoers_name>.
# Idempotent: compares the installed file with this rule set and only reinstalls
# (one password prompt) when they differ.
#
# NOTE: `install` writing into /etc and `systemctl` over units is, in practice,
# equivalent to root. That is unavoidable without a root-owned wrapper script, so
# use a dedicated deploy account on a machine you control (or deploy as root,
# which skips this entirely). The rules are still exact: no wildcards, and every
# path names this project.
ensure_sudoers() {
  resolve_remote_bins || return 1
  [ -n "$SUDO" ] || {
    info "srv_user=root, skipping sudoers setup."
    return 0
  }
  local sudoer_file="$srv_user-$sudoers_name" d
  d=$(deploy_dir) || return 1

  local -a cmds=(
    "$remote_systemctl enable $pname"
    "$remote_systemctl restart $pname"
    "$remote_systemctl stop $pname"
    "$remote_systemctl is-active $pname"
    "$remote_systemctl daemon-reload"
    "$remote_install -d -o root -g root -m 0755 $systemd_root"
    "$remote_install -d -o $srv_user -m 0750 $d"
    "$remote_install -o root -g root -m 0644 $d/$pname.service $sys/$pname.service"
    # Used to compare this rule set against the installed file (see below).
    "$remote_cat /etc/sudoers.d/$sudoer_file"
  )
  if [ -n "$remote_nginx" ]; then
    cmds+=(
      "$remote_nginx -t"
      "$remote_nginx -v"
      "$remote_systemctl reload nginx"
      "$remote_install -o root -g root -m 0644 $d/.webconf /etc/nginx/conf.d/$pname.conf"
      "$remote_install -o root -g root -m 0644 $d/.webconf.prev /etc/nginx/conf.d/$pname.conf"
      "$remote_install -o root -g root -m 0644 /dev/null /etc/nginx/conf.d/$pname.conf"
    )
  fi
  if [ -n "$remote_caddy" ]; then
    cmds+=(
      "$remote_caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile"
      "$remote_caddy version"
      "$remote_systemctl reload caddy"
      "$remote_mkdir -p /etc/caddy/conf.d"
      "$remote_install -o root -g root -m 0644 $d/.webconf /etc/caddy/conf.d/$pname.conf"
      "$remote_install -o root -g root -m 0644 $d/.webconf.prev /etc/caddy/conf.d/$pname.conf"
      "$remote_install -o root -g root -m 0644 /dev/null /etc/caddy/conf.d/$pname.conf"
    )
  fi
  if [ -n "$remote_journalctl" ]; then
    cmds+=("$remote_journalctl -u $pname")
  fi
  local commands
  commands=$(printf '%s, ' "${cmds[@]}")
  commands="${commands%, }"
  local rule="$srv_user ALL=(root) NOPASSWD: $commands"

  # Skip only when the installed file is exactly this rule set. Probing a single
  # command (daemon-reload) hid earlier gaps: a file missing one deploy command
  # still answered the probe, and the deploy then failed at that command with no
  # TTY to prompt on. Comparing the whole rule also picks up a newer main.sh.
  local installed=""
  installed=$(remote "sudo -n $remote_cat /etc/sudoers.d/$sudoer_file" 2>/dev/null) || installed=""
  if [ "$installed" = "$rule" ]; then
    info "sudoers for $srv_user already up to date, skipping."
    return 0
  fi
  if [ ! -t 0 ]; then
    error "First-time sudoers setup needs an interactive terminal on stdin (sudo prompts for a password). Run deploy from a TTY, or install /etc/sudoers.d/$sudoer_file manually."
    return 1
  fi
  warn "Configuring limited passwordless sudo for $srv_user ($sudoer_file)."
  # The candidate is created with mktemp under /root, validated by visudo, then
  # installed with root ownership: never a predictable path.
  #
  # The script travels as an ssh command argument, not on stdin: `ssh -t` with a
  # heredoc sees a non-terminal stdin, refuses to allocate the TTY, and sudo then
  # cannot read the password. Stdin must stay on the terminal for the prompt.
  #
  # The whole script runs as root (one password prompt) so it can verify the
  # installed policy from the deploy user's point of view: a sudoers.d file can
  # be installed and still be ineffective when /etc/sudoers does not include the
  # directory or a later rule (e.g. %wheel ALL=(ALL) ALL placed after the
  # includedir) overrides the NOPASSWD entry.
  local rc=0 script
  script="set -e; FILE=$(sh_quote "$sudoer_file"); RULE=$(sh_quote "$rule"); "
  script+="RUN_USER=$(sh_quote "$srv_user"); PROBE=$(sh_quote "$remote_systemctl daemon-reload"); "
  script+="umask 077; TMP=\$(mktemp /root/sudoers.XXXXXX); "
  script+="printf '%s\\n' \"\$RULE\" > \"\$TMP\"; "
  script+="visudo -cf \"\$TMP\" >/dev/null; "
  script+="mkdir -p /etc/sudoers.d; "
  script+="install -o root -g root -m 0440 \"\$TMP\" \"/etc/sudoers.d/\$FILE\"; "
  script+="rm -f \"\$TMP\"; "
  script+="if su -s /bin/sh -c \"sudo -n \$PROBE\" \"\$RUN_USER\" >/dev/null 2>&1; then "
  script+="echo \"sudoers: /etc/sudoers.d/\$FILE installed and verified\"; exit 0; fi; "
  script+="echo \"sudoers: /etc/sudoers.d/\$FILE installed but NOPASSWD does not take effect\" >&2; "
  script+="if grep -Eq '^[[:space:]]*[@#]includedir[[:space:]]+' /etc/sudoers; then "
  script+="echo '  /etc/sudoers includes a drop-in directory, so a later matching rule overrides this entry:' >&2; "
  script+="echo '  look for a broad rule after the includedir (e.g. %wheel ALL=(ALL) ALL) or a drop-in that sorts after this file.' >&2; "
  script+="grep -nE '^[[:space:]]*[@#]includedir|ALL[[:space:]]*=' /etc/sudoers >&2 || true; "
  script+="else echo '  /etc/sudoers does not include /etc/sudoers.d; add this line once:  @includedir /etc/sudoers.d' >&2; fi; "
  script+="echo \"  rule: \$RULE\" >&2; exit 1"
  # shellcheck disable=SC2029
  ssh -t "$ssh_target" "sudo sh -c $(sh_quote "$script")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    error "sudoers setup failed (see the message above: visudo, sudo, or the post-install verification)"
    return 1
  fi
  info "sudoers configured & verified."
}

# Full systemd deploy: sync build into /srv/http, install service, start.
# Requires limited passwordless sudo for the exact commands in ensure_sudoers.
deploy_systemctl() {
  local skip_build="$1" force_service="$2"
  prepare_deploy "$skip_build" || return 1
  resolve_remote_bins || return 1
  ensure_sudoers || return 1

  # a. render the unit; @RUN_USER@ is the deploy account, so the backend never
  #    runs as root
  sed -e "s/@PNAME@/$pname/g" -e "s|@SRV_DIR@|$systemd_dir|g" -e "s/@RUN_USER@/$srv_user/g" \
    assets/run.service >"$tmp_dir/$pname.service" || return 1

  # b. first-time dirs: a root-owned 0755 parent (never world-writable staging),
  #    then a project dir owned by the deploy user.
  if ! remote "test -d $systemd_root"; then
    info "First-time setup: creating $systemd_root..."
    remote "$SUDO $remote_install -d -o root -g root -m 0755 $systemd_root" || return 1
  fi
  if ! remote "test -d $systemd_dir"; then
    info "First-time setup: creating $systemd_dir..."
    remote "$SUDO $remote_install -d -o $srv_user -m 0750 $systemd_dir" || return 1
  fi

  # c. push the build into the deploy dir (owned by the deploy user, no sudo)
  info "Syncing to $systemd_dir..."
  remote_util "$tmp_dir/web.zip" "$systemd_dir" || return 1
  remote_util "$tmp_dir/$pname.service" "$systemd_dir" || return 1
  sync_conf_if_missing "$systemd_dir" || return 1
  fetch_remote_conf || return 1
  require_xdg_app_name "$(conf_src)" || return 1

  # d. web config + conf.toml flags first, so the restarted backend reads the
  #    final config and the site never points at a half-updated tree
  install_webconf || return 1
  patch_conf_toml || return 1

  # e. extract + install service + start + health check (sudo whitelisted)
  info "Extracting & registering systemd service..."
  remote_bash "$systemd_dir" "$sys" "$pname" "$force_service" "$SUDO" "$remote_systemctl" "$remote_install" \
    "$remote_journalctl" <<'EOF' || return 1
        set -e
        SRV="$1"; SYS="$2"; P="$3"; FORCE="$4"; SUDO="$5"; SYSTEMCTL="$6"; INSTALL="$7"
        JOURNALCTL="$8"
        cd "$SRV" || { echo "Directory not found" >&2; exit 1; }
        [ -f web.zip ] || { echo "web.zip missing" >&2; exit 1; }
        command -v unzip >/dev/null 2>&1 || { echo "unzip missing on remote" >&2; exit 1; }
        unzip -tq web.zip >/dev/null
        # Stop before unpacking: replacing a running executable fails with ETXTBSY.
        $SUDO "$SYSTEMCTL" stop "$P" 2>/dev/null || true
        unzip -qo web.zip
        rm -f web.zip
        chmod +x bin/backend
        # Install whenever the rendered unit differs from the installed one.
        if [ "$FORCE" = "true" ] || [ ! -f "$SYS/${P}.service" ] || ! cmp -s "${SRV}/${P}.service" "$SYS/${P}.service"; then
          $SUDO "$INSTALL" -o root -g root -m 0644 "${SRV}/${P}.service" "$SYS/${P}.service"
          $SUDO "$SYSTEMCTL" daemon-reload
        fi
        rm -f "${SRV}/${P}.service"
        $SUDO "$SYSTEMCTL" enable "$P"
        $SUDO "$SYSTEMCTL" restart "$P"
        # Type=simple reports active as soon as the process is exec'd, so a
        # panic a second later would still look healthy. Require the unit to
        # stay active across a short stability window before declaring success.
        for i in $(seq 1 10); do
          if $SUDO "$SYSTEMCTL" is-active "$P" >/dev/null 2>&1; then
            sleep 2
            $SUDO "$SYSTEMCTL" is-active "$P" >/dev/null 2>&1 && exit 0
          fi
          sleep 1
        done
        echo "Service $P failed to stay active after start; recent log:" >&2
        [ -n "$JOURNALCTL" ] && { $SUDO "$JOURNALCTL" -u "$P" 2>&1 | tail -20 >&2 || true; }
        exit 1
EOF
  info "Systemctl deployment successful."
}

# Local expression of the remote deploy dir for the current deploy_mode (systemctl|tmux).
deploy_dir() {
  case "$deploy_mode" in
  systemctl) printf '%s' "$systemd_dir" ;;
  tmux) printf '%s' "$tmux_dir" ;;
  *) error "Unknown deploy_mode '$deploy_mode' (tmux|systemctl)" && return 1 ;;
  esac
}

synconf() {
  local server="$2" d
  select_server "$server" || return 1
  [ -f conf.server.toml ] || {
    error "conf.server.toml missing — run ./main.sh copyfile and fill in the server's DB/secrets."
    return 1
  }
  d=$(deploy_dir) || return 1
  remote "mkdir -p $d" || return 1
  remote_util conf.server.toml "$d/conf.toml" || return 1
  remote "chmod 600 $d/conf.toml" || return 1
  tighten_deploy_dir "$d" || return 1
  info "conf.server.toml synced to $srv_name:$d/conf.toml"
}

# Copy an env template, keeping an existing file (it may hold local overrides)
# unless force was passed.
# usage: copy_env <src> <dest> <true|false>
copy_env() {
  local src="$1" dest="$2" force="$3"
  if [ -f "$dest" ] && [ "$force" != true ]; then
    info "$dest exists, keeping it (use 'copyfile force' to overwrite)."
    return 0
  fi
  cp "$src" "$dest" || return 1
}

copyfile() {
  local force=false arg
  for arg in "$@"; do
    case "$arg" in
    force) force=true ;;
    esac
  done

  # deploy.conf carries host/domain data and is gitignored; the tracked template
  # lives in assets/. bootstrap commands run on the template until this writes it.
  if [ -f ./assets/deploy.conf ]; then
    if [ -f ./deploy.conf ] && [ "$force" = false ]; then
      info "deploy.conf already exists, keeping it (use 'copyfile force' to overwrite)."
    else
      cp ./assets/deploy.conf ./deploy.conf
      info "Wrote deploy.conf from template — set servers[], domains and apps[]."
    fi
  else
    warn "No assets/deploy.conf template, skipping (create deploy.conf manually)."
  fi

  if [ -f ./assets/conf.toml ]; then
    # conf.toml holds the jwt secrets and every credential. Overwriting it with
    # the template wipes them and the app refuses to start, so only write when
    # the file is absent (or force was passed).
    if [ -f ./conf.toml ] && [ "$force" = false ]; then
      warn "conf.toml already exists, keeping it (use 'copyfile force' to overwrite)."
    else
      cp ./assets/conf.toml ./conf.toml
      info "Wrote conf.toml from template — fill in jwt.secret.adm / jwt.secret.usr."
    fi
    # conf.server.toml is the deployment copy: server DB/domains/secrets, kept
    # apart so a deploy never uses (or overwrites) the local dev config.
    if [ -f ./conf.server.toml ] && [ "$force" = false ]; then
      warn "conf.server.toml already exists, keeping it (use 'copyfile force' to overwrite)."
    else
      cp ./assets/conf.toml ./conf.server.toml
      info "Wrote conf.server.toml from template — fill in the server DB/domains/secrets."
    fi
  else
    info "No assets/conf.toml template, skipping (create conf.toml/conf.server.toml manually)."
  fi

  local entry name path cmd out_dir dev_env prod_env
  dev_env=./assets/nuxt.env
  prod_env=./assets/nuxt.env.production
  [ -f "$prod_env" ] || warn "$prod_env missing, .env.production will copy from the dev template."
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    # An existing .env/.env.production may hold local overrides; never clobber
    # it silently (this used to reset the dev env on every `copyfile`).
    copy_env "$dev_env" "$path/.env" "$force"
    # Production gets its own template so a dev build's localhost API base can
    # never leak into a deployed bundle.
    if [ -f "$prod_env" ]; then
      copy_env "$prod_env" "$path/.env.production" "$force"
    else
      copy_env "$dev_env" "$path/.env.production" "$force"
    fi
  done
}

init() {
  command -v gowatch >/dev/null 2>&1 || go install github.com/silenceper/gowatch@latest
  command -v gowatch >/dev/null 2>&1 || {
    error "gowatch not on PATH after install (check GOBIN)"
    return 1
  }
  if ! command -v swag >/dev/null 2>&1; then
    info "Installing swag..."
    go install github.com/swaggo/swag/v2/cmd/swag@v2.0.0-rc6 || {
      error "swag install failed."
      return 1
    }
    command -v swag >/dev/null 2>&1 || {
      error "swag not found on PATH after install (check GOBIN)."
      return 1
    }
  fi
  git submodule update --init --recursive || return 1
  mkdir -p bin
  # pnpm install and the submodule must be in place before docs: swag init walks
  # the workspace and gen:api runs through pnpm.
  run_in_dir web pnpm install || return 1
  go mod tidy || {
    error "go mod tidy failed"
    return 1
  }
  docs || return 1
}

docs() {
  info "Generating Swagger documentation"
  gen_swagger || return 1
  info "Regenerating frontend SDK"
  gen_sdk || return 1
}

# Lint + format gate for the Go backend and the deploy scripts.
#
# Formatting is checked with the standalone gofumpt/gci binaries because
# golangci-lint 2.14's built-in gofumpt formatter is unreliable (see
# .golangci.yml). Every tool is required: a missing formatter used to print an
# empty diff and report success, which is worse than failing loudly.
#
# Usage: main.sh lint        (check)
#        main.sh lint fix    (apply formatting fixes first)
lint() {
  local fix=false arg
  for arg in "$@"; do
    case "$arg" in
    fix) fix=true ;;
    -*)
      error "Unknown lint option: $arg"
      usage >&2
      return 1
      ;;
    *)
      error "Unexpected lint argument: $arg"
      usage >&2
      return 1
      ;;
    esac
  done

  local gobin="${GOBIN:-$HOME/.local/share/go/bin}"
  local failed=0 missing=0 tool unformatted
  info "Lint: tool preflight"
  for tool in gofumpt gci staticcheck golangci-lint; do
    if [ ! -x "$gobin/$tool" ]; then
      error "missing $gobin/$tool"
      missing=1
    fi
  done
  for tool in go shellcheck; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      error "missing $tool on PATH"
      missing=1
    fi
  done
  if [ "$missing" -ne 0 ]; then
    error "ABORTING: install the missing tools (see AGENTS.md -> Lint) and re-run"
    return 1
  fi
  success "all tools present"

  if [ "$fix" = true ]; then
    info "Lint: formatting (gofumpt + gci)"
    "$gobin/gofumpt" -w . || return 1
    "$gobin/gci" write -s standard -s default -s 'Prefix(webgx)' . || return 1
  fi

  info "Lint: formatting check"
  unformatted=$("$gobin/gofumpt" -l . 2>/dev/null | grep -v '^$' || true)
  if [ -n "$unformatted" ]; then
    error "gofumpt wants to rewrite:"
    echo "$unformatted"
    error "run: ./main.sh lint fix"
    failed=1
  else
    success "gofumpt: clean"
  fi

  if [ -n "$("$gobin/gci" diff -s standard -s default -s 'Prefix(webgx)' . 2>/dev/null || true)" ]; then
    error "gci wants to reorder imports (run ./main.sh lint fix)"
    failed=1
  else
    success "gci: clean"
  fi

  info "Lint: go build"
  go build ./... || {
    error "build failed"
    failed=1
  }

  info "Lint: go vet"
  go vet ./... || {
    error "vet failed"
    failed=1
  }

  info "Lint: staticcheck"
  "$gobin/staticcheck" ./... || {
    error "staticcheck failed"
    failed=1
  }

  info "Lint: golangci-lint"
  "$gobin/golangci-lint" run ./... || {
    error "golangci-lint failed"
    failed=1
  }

  info "Lint: shellcheck (deploy scripts)"
  shellcheck -x main.sh || {
    error "shellcheck failed"
    failed=1
  }

  echo
  if [ "$failed" -ne 0 ]; then
    error "LINT FAILED"
    return 1
  fi
  success "ALL CHECKS PASSED"
}

# In-place sed for this platform; writes the command into the array named $1.
sed_in_place() {
  local -n out=$1
  if [[ "$OSTYPE" == "darwin"* ]]; then
    out=(sed -i "")
  else
    out=(sed -i)
  fi
}

# Set detected_db_name to the [db] name in conf.toml/conf.server.toml, or empty
# when absent or not a bare identifier the driver accepts.
detect_db_name() {
  detected_db_name=""
  local f name
  for f in conf.toml conf.server.toml; do
    [ -f "$f" ] || continue
    name=$(sed -n '/^\[db\]/,/^\[/ s/^[[:space:]]*name[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | head -n1)
    if [ -n "$name" ]; then
      detected_db_name="$name"
      break
    fi
  done
  if [ -n "$detected_db_name" ] && [[ ! "$detected_db_name" =~ ^[A-Za-z0-9_]+$ ]]; then
    warn "Unusual database name '$detected_db_name'; leaving [db] name to the rename."
    detected_db_name=""
  fi
}

# Point [db] name at $2 in config file $1, when the file has one.
set_db_name() {
  local file=$1 target=$2
  [ -f "$file" ] || return 0
  local -a sed_cmd
  sed_in_place sed_cmd
  "${sed_cmd[@]}" '/^\[db\]/,/^\[/ s/^\([[:space:]]*name[[:space:]]*=[[:space:]]*\).*/\1"'"$target"'"/' "$file"
}

# Point [db] name at $1 in every config that carries one.
rewrite_db_names() {
  local target=$1 f
  for f in conf.toml conf.server.toml assets/conf.toml; do
    set_db_name "$f" "$target"
  done
}

# Capture each config's own [db] name so a plain rename can restore it after the
# global replacement. Fills db_names[<file>].
declare -A db_names=()
capture_db_names() {
  db_names=()
  local f name
  for f in conf.toml conf.server.toml; do
    [ -f "$f" ] || continue
    name=$(sed -n '/^\[db\]/,/^\[/ s/^[[:space:]]*name[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | head -n1)
    [ -n "$name" ] || continue
    if [[ "$name" =~ ^[A-Za-z0-9_]+$ ]]; then
      db_names["$f"]="$name"
    else
      warn "Unusual database name '$name' in $f; leaving it to the rename."
    fi
  done
}

# Replace every occurrence of $1 with $2 in project text files and rename any
# directory named after it, deepest first. Skips .git, heavy/generated trees and
# the read-only natholdallas submodule.
replace_project_name() {
  local old=$1 new=$2 d base old_esc new_esc
  local -a sed_cmd
  sed_in_place sed_cmd
  old_esc=$(sed 's/[\/&\\]/\\&/g' <<<"$old")
  new_esc=$(sed 's/[\/&\\]/\\&/g' <<<"$new")
  find . \
    \( -name ".git" \
    -o -name "node_modules" \
    -o -name ".nuxt" \
    -o -name ".output" \
    -o -name "dist" \
    -o -name "docs" \
    -o -name "logs" \
    -o -name "media" \
    -o -name "bin" \
    -o -name "go.sum" \
    -o -name "pnpm-lock.yaml" \
    -o -name "target" \
    -o -name "build" \
    -o -name ".gradle" \
    -o -name ".kotlin" \
    -o -name "*.pem" \
    -o -path "./web/packages/natholdallas" \) -prune \
    -o -type f \
    \( -name "*.go" -o -name "*.md" -o -name "*.mod" -o -name "*.toml" \
    -o -name "*.service" -o -name "*.sh" -o -name "*.json" \
    -o -name "*.yml" -o -name "*.yaml" -o -name "*.ts" \
    -o -name "*.tsx" -o -name "*.vue" -o -name "*.nuxtrc" \
    -o -name "*.conf" -o -name "*.rs" -o -name "*.kt" -o -name "*.kts" \
    -o -name "*.xml" -o -name "*.pro" -o -name "*.css" -o -name "*.scss" \
    -o -name "*.html" -o -name "*.example" -o -name "Caddyfile*" \
    -o -name "*.env" -o -name "*.lock" -o -name ".gitmodules" \) \
    -exec "${sed_cmd[@]}" "s/${old_esc}/${new_esc}/g" {} +
  # sed rewrites file contents only; directories named after the project (the
  # Android package path com/<pname>/...) need an explicit rename, deepest first.
  find . \
    \( -name ".git" -o -name "node_modules" -o -name "target" \
    -o -name ".gradle" -o -name "build" -o -name ".nuxt" \
    -o -name ".output" -o -name "dist" \
    -o -path "./web/packages/natholdallas" \) -prune \
    -o -type d -name "*${old}*" -print | sort -r |
    while IFS= read -r d; do
      base="${d##*/}"
      mv "$d" "${d%/*}/${base//"$old"/"$new"}"
    done
}

# Download the shared Nuxt modules repository and place its files directly in
# $2 without .git metadata, so the project owns them as regular files instead
# of binding a git submodule.
download_shared_modules() {
  local url=$1 dest=$2 tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/${pname}-natholdallas.XXXXXX") || {
    error "cannot create temp dir for shared modules"
    return 1
  }
  if ! git clone --depth 1 -- "$url" "$tmp"; then
    rm -rf "$tmp"
    error "Failed to download shared modules from '$url'"
    return 1
  fi
  rm -rf "$tmp/.git"
  rm -rf "$dest"
  mkdir -p "$(dirname "$dest")" || {
    rm -rf "$tmp"
    return 1
  }
  if ! cp -a "$tmp/." "$dest/"; then
    rm -rf "$tmp" "$dest"
    error "Failed to copy shared modules into '$dest'"
    return 1
  fi
  rm -rf "$tmp"
  info "Downloaded shared modules into $dest (no submodule binding)"
}

renewal() {
  local new_name="" skip_backup=false arg
  for arg in "$@"; do
    case "$arg" in
    no-backup) skip_backup=true ;;
    -*)
      error "Unknown renewal option: $arg"
      usage >&2
      return 1
      ;;
    *)
      if [ -n "$new_name" ]; then
        error "Unexpected renewal argument: $arg"
        return 1
      fi
      new_name="$arg"
      ;;
    esac
  done
  if [ -z "$new_name" ]; then
    read -rp "Input new project name: " new_name
  fi
  if [ -z "$new_name" ]; then
    warn "Missing Project Name."
    return 0
  fi
  validate_pname "$new_name" || return 1
  if [ "$new_name" = "$pname" ]; then
    warn "New name '$new_name' equals the current name; nothing to do."
    return 0
  fi
  # renewal deletes .git before touching the tree, so uncommitted work would be
  # unrecoverable: refuse to start unless the worktree is clean.
  if [ -d .git ] && [ -n "$(git status --porcelain)" ]; then
    error "Working tree is dirty; commit or stash your changes before renewal."
    return 1
  fi

  echo -e "Project Initialization & Reset"
  echo "--------------------------------------------------"
  echo "This script will perform the following IRREVERSIBLE actions:"
  echo -e "1. GLOBAL REPLACE: All occurrences of '$pname' (including main.sh) will be changed to '$new_name'."
  echo -e "2. GIT RESET: The existing .git directory will be DELETED."
  if [ "$skip_backup" = true ]; then
    echo -e "   (no-backup: no git bundle, no conf.toml/conf.server.toml copy — history and secrets are LOST)"
  else
    echo -e "   (history is bundled next to the repo first)"
  fi
  echo -e "3. RE-INIT: A new git repository will be initialized in this directory."
  echo -e "4. CONFIG: .env files will be recreated from assets/; conf.toml and conf.server.toml are kept, including their [db] name."
  echo -e "5. SHARED MODULES: web/packages/natholdallas will be downloaded as regular files (no .gitmodules / submodule)."
  echo "--------------------------------------------------"

  # prompt for user confirmation
  read -rp "Are you sure you want to proceed? (y/N): " confirm
  if [[ "$confirm" =~ ^[yY](es)?$ ]]; then
    local backup_prefix db_name=""
    backup_prefix="$(dirname "$PWD")/${pname}-pre-renewal-$(date +%Y%m%d-%H%M%S)"
    if [ "$skip_backup" = true ]; then
      warn "Skipping backups (no-backup): git history and conf.toml/conf.server.toml are unrecoverable, and [db] name follows the rename."
    else
      if git rev-parse --verify HEAD >/dev/null 2>&1; then
        if ! git bundle create "${backup_prefix}.bundle" --all >/dev/null; then
          error "git bundle failed; aborting before .git is deleted."
          return 1
        fi
        info "Git history backed up to ${backup_prefix}.bundle"
      else
        warn "No commits to bundle; skipping git history backup."
      fi
      # The live database is named after the old project; remember it so the
      # rename does not repoint the app at a database that does not exist.
      if [ -f conf.toml ] || [ -f conf.server.toml ]; then
        detect_db_name
        db_name="$detected_db_name"
        if [ -f conf.toml ]; then
          cp conf.toml "${backup_prefix}.conf.toml" || return 1
          info "conf.toml backed up to ${backup_prefix}.conf.toml"
        fi
        if [ -f conf.server.toml ]; then
          cp conf.server.toml "${backup_prefix}.conf.server.toml" || return 1
          info "conf.server.toml backed up to ${backup_prefix}.conf.server.toml"
        fi
      fi
    fi
    # Fetch shared modules while the original repository is still intact, so a
    # download failure aborts before .git is deleted.
    local shared_url="https://github.com/natholdallas/nuxt-modules.git" configured_url
    if [ -f .gitmodules ]; then
      configured_url=$(git config --file .gitmodules --get submodule.web/packages/natholdallas.url 2>/dev/null || true)
      if [ -n "$configured_url" ]; then
        shared_url="$configured_url"
      fi
    fi
    if ! download_shared_modules "$shared_url" web/packages/natholdallas; then
      error "Shared module download failed; aborting before .git is deleted."
      return 1
    fi
    # reset git directory
    rm -rf .git
    rm -f .gitmodules
    replace_project_name "$pname" "$new_name"
    # sed pointed [db] name at the new project. Keep the existing database when
    # a backup preserved it; otherwise sanitize the new name, because the DB
    # driver only accepts bare identifiers (letters, digits, underscore) and a
    # pname may contain hyphens.
    local db_target
    db_target="${db_name:-${new_name//-/_}}"
    rewrite_db_names "$db_target"
    if [ -n "$db_name" ]; then
      info "conf.toml/conf.server.toml [db] name kept as '$db_name'"
    else
      info "conf.toml/conf.server.toml [db] name set to '$db_target' (bare identifier)"
    fi
    # initialize git repository; shared modules were downloaded as plain files
    # before .git was deleted, so no submodule entry is created.
    git init || return 1
    # copy file
    copyfile || return 1
    # initialize project
    init || {
      error "Project init failed; fix the reported step and re-run ./main.sh init."
      return 1
    }
    # add all files & commit
    git add -A
    git commit -m "initialize"
    success "Project initialized successfully."
  fi
}

# Rename the project in place: global replace of the project name while keeping
# .git, the submodule and the existing database name. Unlike `renewal` it never
# deletes history, re-inits git, or recreates .env files.
rename() {
  local new_name="" arg
  for arg in "$@"; do
    case "$arg" in
    -*)
      error "Unknown rename option: $arg"
      usage >&2
      return 1
      ;;
    *)
      if [ -n "$new_name" ]; then
        error "Unexpected rename argument: $arg"
        return 1
      fi
      new_name="$arg"
      ;;
    esac
  done
  if [ -z "$new_name" ]; then
    read -rp "Input new project name: " new_name
  fi
  if [ -z "$new_name" ]; then
    warn "Missing Project Name."
    return 0
  fi
  validate_pname "$new_name" || return 1
  if [ "$new_name" = "$pname" ]; then
    warn "New name '$new_name' equals the current name; nothing to do."
    return 0
  fi

  echo "Project Rename"
  echo "--------------------------------------------------"
  echo "This keeps the existing repository and history:"
  echo -e "1. GLOBAL REPLACE: All occurrences of '$pname' (including main.sh) will be changed to '$new_name'."
  echo -e "2. GIT: .git is kept; no history is deleted and no re-init happens."
  echo -e "3. CONFIG: .env files are not recreated; conf.toml/conf.server.toml keep their [db] name."
  echo "--------------------------------------------------"

  read -rp "Are you sure you want to proceed? (y/N): " confirm
  if [[ "$confirm" =~ ^[yY](es)?$ ]]; then
    local f db_target
    db_target="${new_name//-/_}"
    capture_db_names
    replace_project_name "$pname" "$new_name"
    for f in conf.toml conf.server.toml; do
      [ -f "$f" ] || continue
      if [ -n "${db_names[$f]:-}" ]; then
        set_db_name "$f" "${db_names[$f]}"
        info "$f [db] name kept as '${db_names[$f]}'"
      else
        set_db_name "$f" "$db_target"
        info "$f [db] name set to '$db_target' (bare identifier)"
      fi
    done
    set_db_name assets/conf.toml "$db_target"
    success "Renamed '$pname' -> '$new_name'. Review with 'git diff', then commit with ./main.sh push."
  fi
}

cleanup() {
  [ -n "$tmp_dir" ] && [ -d "$tmp_dir" ] || return 0
  rm -rf "$tmp_dir"
  info "Cleaned up $tmp_dir"
  tmp_dir=""
}

on_interrupt() {
  if [ "${current_cmd:-}" = dev ] && [ -n "${dev_created_session:-}" ] &&
    tmux has-session -t "=$dev_created_session" 2>/dev/null; then
    warn "Stopping tmux session: $dev_created_session"
    tmux kill-session -t "=$dev_created_session" 2>/dev/null
  fi
  exit 1
}

serverlog() {
  local server="" arg="$2"
  if [ -n "$arg" ] && is_server "$arg"; then
    server="$arg"
    arg="$3"
  fi
  select_server "$server" || return 1
  # `once` is a mode, not a line count: resolve it before defaulting `lines`,
  # otherwise journalctl received "-n once" and errored out.
  local follow=true lines=100
  case "$arg" in
  once) follow=false ;;
  "") : ;;
  *)
    if [[ "$arg" =~ ^[0-9]+$ ]]; then
      lines="$arg"
    else
      warn "Unknown serverlog argument '$arg' (expected 'once' or a line count)."
    fi
    ;;
  esac
  if [ "$follow" = true ]; then
    ssh -t "$ssh_target" "$SUDO journalctl -u $pname -n $lines -f"
  else
    ssh -t "$ssh_target" "$SUDO journalctl -u $pname -n $lines"
  fi
}

clean() {
  find . -name "node_modules" -type d -prune -exec rm -rf {} +
  find . -name "dist" -type d -prune -exec rm -rf {} +
  find . -name ".nuxt" -type d -prune -exec rm -rf {} +
  find . -name ".output" -type d -prune -exec rm -rf {} +
}

push() {
  local commit_info sub_module=false arg
  for arg in "${@:2}"; do
    case "$arg" in
    sub-module) sub_module=true ;;
    -*) error "Unknown push option: $arg"; usage >&2; return 1 ;;
    *) commit_info="$arg" ;;
    esac
  done
  if [ -z "$commit_info" ]; then
    warn "Missing commit message, using default 'upd'"
    commit_info=upd
  fi

  # git scope: the main repo, or the natholdallas submodule with sub-module
  local -a g=(git)
  if [ "$sub_module" = true ]; then
    if [ ! -e "web/packages/natholdallas/.git" ]; then
      error "Submodule 'web/packages/natholdallas' is not initialized."
      return 1
    fi
    g=(git -C web/packages/natholdallas)
  fi

  if [ -z "$("${g[@]}" status --porcelain)" ]; then
    info "Working tree clean — already committed, skipping commit."
  else
    "${g[@]}" add -A
    if ! "${g[@]}" commit -m "$commit_info"; then
      error "Commit failed, aborting push."
      return 1
    fi
  fi
  local branch
  branch=$("${g[@]}" branch --show-current 2>/dev/null)
  if [ -z "$branch" ]; then
    warn "Detached HEAD — cannot determine upstream."
  elif ! "${g[@]}" config "branch.$branch.remote" >/dev/null 2>&1 && ! "${g[@]}" branch -r | grep -q "origin/$branch$"; then
    warn "No upstream for branch '$branch'. Set upstream: git push -u origin $branch"
  fi
  "${g[@]}" push
}

# Update every submodule declared in .gitmodules with `git pull --ff-only`.
# On a fresh clone `git submodule update` leaves a detached HEAD, so a
# submodule without a branch is switched to the remote default branch first.
pull() {
  local arg
  for arg in "${@:2}"; do
    error "Unknown pull option: $arg"
    usage >&2
    return 1
  done

  local -a paths=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] && paths+=("$line")
  done < <(git config --file .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null | awk '{print $2}')
  if [ "${#paths[@]}" -eq 0 ]; then
    warn "No submodules declared in .gitmodules."
    return 0
  fi

  local path branch failed=0
  for path in "${paths[@]}"; do
    if [ ! -e "$path/.git" ]; then
      info "Initializing submodule $path"
      if ! git submodule update --init --recursive -- "$path"; then
        failed=1
        continue
      fi
    fi
    branch=$(git -C "$path" branch --show-current 2>/dev/null)
    if [ -z "$branch" ]; then
      branch=$(git -C "$path" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)
      branch=${branch#origin/}
      if [ -z "$branch" ]; then
        error "Cannot determine the default branch of submodule '$path'."
        failed=1
        continue
      fi
      info "Checking out '$branch' in $path (detached HEAD)"
      if ! git -C "$path" checkout "$branch"; then
        failed=1
        continue
      fi
    fi
    info "Pulling $path ($branch)"
    git -C "$path" pull --ff-only || failed=1
  done
  [ "$failed" -eq 0 ] && info "Submodules updated. Commit the new pointer with: ./main.sh push \"...\""
  return "$failed"
}

# Create a GitHub repo, bind origin, set upstream (never pushes). Usage: README.
initremote() {
  local visibility=private name="$pname" answer="" arg
  for arg in "$@"; do
    case "$arg" in
    -*) error "Unknown initremote option: $arg"; usage >&2; return 1 ;;
    *) name="$arg" ;;
    esac
  done

  # preflight: gh CLI must be installed and authenticated
  if ! command -v gh >/dev/null 2>&1; then
    error "gh CLI not found, please install it first: https://cli.github.com"
    return 1
  fi
  if ! gh auth status >/dev/null 2>&1; then
    error "gh not authenticated, please run: gh auth login"
    return 1
  fi

  # remember whether origin already exists, to decide bind vs rebind below
  local had_origin=false
  if git remote get-url origin >/dev/null 2>&1; then
    had_origin=true
    warn "Remote origin already exists: $(git remote get-url origin)"
  fi

  read -rp "Create Public repo? (y/N): " answer || answer=""
  case "$answer" in y | Y | yes | YES) visibility=public ;; esac

  # step 1: create the repo on GitHub (no push, no README)
  info "Creating GitHub repo '$name' ($visibility)..."
  gh repo create "$name" --"$visibility" || return 1

  # step 2: bind the new repo as origin
  local owner_repo proto want_url current_url
  owner_repo=$(gh repo view "$name" --json nameWithOwner -q .nameWithOwner 2>/dev/null)
  if [ -z "$owner_repo" ]; then
    error "Could not resolve repo '$name'."
    return 1
  fi
  # build the repo url according to gh's configured protocol (ssh/https)
  proto=$(gh config get git_protocol 2>/dev/null || echo https)
  if [ "$proto" = "ssh" ]; then
    want_url="git@github.com:$owner_repo.git"
  else
    want_url="https://github.com/$owner_repo.git"
  fi
  if [ "$had_origin" = true ]; then
    current_url=$(git remote get-url origin)
    if [ "$current_url" != "$want_url" ]; then
      warn "Rebinding origin: $current_url -> $want_url"
      git remote set-url origin "$want_url" || return 1
    else
      info "Origin already points at $want_url"
    fi
  else
    info "Adding remote origin -> $want_url"
    git remote add origin "$want_url" || return 1
  fi

  # step 3: set upstream (equivalent to push -u) WITHOUT pushing
  local branch
  branch=$(git branch --show-current 2>/dev/null)
  if [ -n "$branch" ]; then
    git config "branch.$branch.remote" origin || return 1
    git config "branch.$branch.merge" "refs/heads/$branch" || return 1
    success "Upstream set: $branch -> origin/$branch (nothing pushed)"
  else
    warn "Detached HEAD — skipping upstream setup."
  fi

  success "Repo: $(gh repo view "$name" --json url -q .url 2>/dev/null)"
  warn "Push later with: ./main.sh push \"commit message\""
}

# =============================================================================
# Web server auto-configuration (nginx / caddy)
# =============================================================================

# Every site endpoint: each app name (its site), then api and media.
# Adding an app to apps[] automatically adds its endpoint here.
endpoints() {
  local entry nm
  for entry in "${apps[@]}"; do
    IFS='|' read -r nm _ <<<"$entry"
    printf '%s\n' "$nm"
  done
  printf '%s\n' api media
}

# Print the domain for an endpoint (empty when unset): domain_<endpoint>.
domain_of() {
  local var="domain_$1"
  printf '%s' "${!var:-}"
  return 0
}

# Print configured domains as "endpoint=domain" list (for success messages).
get_domain_list() {
  local ep d out=()
  while IFS= read -r ep; do
    d=$(domain_of "$ep")
    [ -n "$d" ] && out+=("$ep=$d")
  done < <(endpoints)
  printf '%s' "${out[*]}"
}

# Append auto-derived env vars for an app (NUXT_PUBLIC_API_BASE / SITE_URL):
# the site endpoint is the app's own name, the API endpoint is always `api`.
# Explicit entries already in the envs array win.
# usage: auto_envs <app> <envs_array_name>
auto_envs() {
  local app="$1" api_d site_d v found
  local -n _envs="$2"
  api_d=$(domain_of api) || api_d=""
  site_d=$(domain_of "$app") || site_d=""
  if [ -n "$api_d" ]; then
    found=0
    for v in "${_envs[@]}"; do [ "${v%%=*}" = "NUXT_PUBLIC_API_BASE" ] && found=1; done
    [ $found -eq 0 ] && _envs+=("NUXT_PUBLIC_API_BASE=https://$api_d")
  fi
  if [ -n "$site_d" ]; then
    found=0
    for v in "${_envs[@]}"; do [ "${v%%=*}" = "NUXT_PUBLIC_SITE_URL" ] && found=1; done
    [ $found -eq 0 ] && _envs+=("NUXT_PUBLIC_SITE_URL=https://$site_d")
  fi
  return 0
}

# Resolve the absolute deploy dir on the remote (nginx/caddy root needs absolutes).
remote_abs_dir() {
  if [ "$deploy_mode" = "tmux" ]; then
    remote "cd $tmux_dir && pwd" || return 1
  else
    deploy_dir
  fi
}

# Read a key from a section of a conf.toml (comments/quotes stripped).
# usage: conf_get <file> <section> <key>   — returns 1 when the file/key is absent.
conf_get() {
  local file="$1" key="$3" sect="[$2]"
  [ -f "$file" ] || return 1
  awk -v s="$sect" -v k="$key" '
    { line = $0; sub(/#.*/, "", line); gsub(/^[ \t]+|[ \t]+$/, "", line) }
    line == "" { next }
    line ~ /^\[/ { insec = (line == s); next }
    !insec { next }
    index(line, "=") == 0 { next }
    { key = line; sub(/[ \t]*=.*/, "", key); if (key != k) next
      val = line; sub(/^[^=]*=[ \t]*/, "", val); gsub(/"/, "", val); print val; exit }
  ' "$file"
}

# Pick the conf.toml the rendered site config is derived from: the downloaded
# remote conf when available, else the deployment config, else the dev config.
conf_src() {
  if [ -n "${tmp_dir:-}" ] && [ -f "$tmp_dir/remote-conf.toml" ]; then
    printf '%s' "$tmp_dir/remote-conf.toml"
  elif [ -f conf.server.toml ]; then
    printf '%s' conf.server.toml
  else
    printf '%s' conf.toml
  fi
}

# Copy the remote conf.toml into the packaging dir, so the rendered site config
# is derived from the file the service will actually read. A missing remote file
# leaves the local conf.toml in use.
fetch_remote_conf() {
  local remote_conf
  remote_conf="$(deploy_dir)/conf.toml"
  remote "test -f $remote_conf" || return 0
  ensure_tmp_dir || return 1
  if ! remote "cat $remote_conf" >"$tmp_dir/remote-conf.toml"; then
    rm -f "$tmp_dir/remote-conf.toml"
    warn "cannot read $remote_conf, falling back to the local conf.toml"
  fi
  return 0
}

# Derive the reverse-proxy upstream and the client body limit from conf.toml so
# they cannot drift from the backend config. Environment variables win, and the
# remote conf.toml is preferred over the local server/dev config when available.
resolve_webconf_vars() {
  local port bl src
  src=$(conf_src)
  if [ -n "${WEB_API_ADDR:-}" ]; then
    web_api_addr="$WEB_API_ADDR"
  else
    port=$(conf_get "$src" app port) || port=""
    web_api_addr="127.0.0.1:${port:-8080}"
  fi
  if [ -n "${CLIENT_MAX_BODY:-}" ]; then
    client_max_body="$CLIENT_MAX_BODY"
  else
    bl=$(conf_get "$src" app body-limit) || bl=""
    case "$bl" in
    "")
      client_max_body="20m"
      ;;
    *[kKmMgG]) client_max_body="$bl" ;;
    *) client_max_body="${bl}m" ;;
    esac
  fi
  [[ $client_max_body =~ ^[0-9]+[kKmMgG]?$ ]] || {
    error "client_max_body '$client_max_body' must look like 20m"
    return 1
  }
  # Caddy spells the same limit with a byte unit suffix (20m -> 20MB).
  case "$client_max_body" in
  *[kK]) client_max_body_caddy="${client_max_body%[kK]}KB" ;;
  *[mM]) client_max_body_caddy="${client_max_body%[mM]}MB" ;;
  *[gG]) client_max_body_caddy="${client_max_body%[gG]}GB" ;;
  *) client_max_body_caddy="${client_max_body}MB" ;;
  esac
  return 0
}

# With resources.xdg on, the backend derives log/media/cache from the XDG bases
# under [app] name, while the systemd unit provides StateDirectory=@PNAME@.
# Both must agree, so a mismatch is rejected instead of silently serving a
# different directory than the backend writes to.
# usage: require_xdg_app_name <conf file>
require_xdg_app_name() {
  local src="$1" xdg name
  xdg=$(conf_get "$src" resources xdg) || xdg=""
  [ "${xdg:-true}" = "true" ] || return 0
  name=$(conf_get "$src" app name) || name=""
  [ "${name:-app}" = "$pname" ] && return 0
  error "resources.xdg=true derives XDG dirs from [app] name, but [app] name='${name:-app}' != pname='$pname' in deploy.conf."
  error "Set [app] name = $pname in $src, or set resources.xdg = false to keep using resources.log/cache/media."
  return 1
}

# The media dir the site must serve, mirroring AppConf.LoadApp: with XDG on it
# is <XDG_DATA_HOME>/<pname>/media, spelled by the systemd unit (/var/lib) or by
# the tmux $HOME bases; with XDG off it is resources.media, resolved against the
# deploy dir when relative (the backend's WorkingDirectory).
# usage: resolve_media_dir <abs_deploy_dir>
resolve_media_dir() {
  local abs_dir="$1" src xdg media
  src=$(conf_src)
  require_xdg_app_name "$src" || return 1
  xdg=$(conf_get "$src" resources xdg) || xdg=""
  if [ "${xdg:-true}" = "true" ]; then
    if [ "$deploy_mode" = "tmux" ]; then
      local home
      # Single quotes are intentional: $HOME expands on the remote host.
      # shellcheck disable=SC2016
      home=$(remote 'printf "%s" "$HOME"') || return 1
      [ -n "$home" ] || {
        error "cannot read \$HOME on $ssh_target to resolve the XDG data dir"
        return 1
      }
      printf '%s/.local/share/%s/media' "$home" "$pname"
    else
      printf '/var/lib/%s/media' "$pname"
    fi
    return 0
  fi
  media=$(conf_get "$src" resources media) || media=""
  # Mirrors LoadApp's default: resources.media is "media" when unset.
  media="${media:-media}"
  case "$media" in
  /*) printf '%s' "${media%/}" ;;
  *) printf '%s/%s' "$abs_dir" "${media%/}" ;;
  esac
}

# Built-in SPA site block, used for an app endpoint that has no
# assets/<kind>/<endpoint>.conf override. Adding an app + domain_<app> therefore
# needs no new template file. Mirrors assets/{nginx,caddy}/{usr,adm}.conf: the
# site proxies every backend surface (same-origin mode) and serves /media.
# usage: default_site <nginx|caddy> <domain> <public dir> <media dir>
default_site() {
  local kind="$1" domain="$2" dir="$3" media="$4"
  case "$kind" in
  nginx)
    cat <<EOF
# Auto-generated by main.sh ($domain) — no assets/nginx/<endpoint>.conf, default SPA block
server {
    listen 80;
    server_name $domain;
    root $dir;
    index index.html;
    client_max_body_size $client_max_body;

    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;
    add_header Referrer-Policy no-referrer always;
    add_header Permissions-Policy "camera=(), microphone=(), geolocation=()" always;
    add_header Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-inline' https://telegram.org; connect-src 'self' https:; img-src 'self' data: blob: https:; media-src 'self' blob: https:; style-src 'self' 'unsafe-inline'; font-src 'self' data:; frame-src https://oauth.telegram.org https://telegram.org; frame-ancestors 'none'; base-uri 'self'; form-action 'self'; object-src 'none'" always;

    # hashed build assets can be cached forever
    location /_nuxt/ {
        expires 1y;
        add_header Cache-Control "public, immutable";
        try_files \$uri =404;
    }

    # same-origin deployment (NUXT_PUBLIC_API_BASE=same-origin): every backend
    # surface, including the auth cookie path
    location ~ ^/(api|usr|adm)/ {
        proxy_pass http://$web_api_addr;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    # media with no media domain (resources.media-url empty → relative /media/...)
    location /media/ {
        alias $media/;
        autoindex off;
        add_header X-Content-Type-Options nosniff always;
        add_header Referrer-Policy no-referrer always;
    }

    location / {
        try_files \$uri \$uri/ /index.html;
    }
}
EOF
    ;;
  caddy)
    cat <<EOF
# Auto-generated by main.sh ($domain) — no assets/caddy/<endpoint>.conf, default SPA block
$domain {
    encode gzip zstd

    request_body {
        max_size $client_max_body_caddy
    }

    header {
        X-Content-Type-Options nosniff
        X-Frame-Options DENY
        Referrer-Policy no-referrer
        Permissions-Policy "camera=(), microphone=(), geolocation=()"
        Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-inline' https://telegram.org; connect-src 'self' https:; img-src 'self' data: blob: https:; media-src 'self' blob: https:; style-src 'self' 'unsafe-inline'; font-src 'self' data:; frame-src https://oauth.telegram.org https://telegram.org; frame-ancestors 'none'; base-uri 'self'; form-action 'self'; object-src 'none'"
    }

    @static path /_nuxt/*
    header @static Cache-Control "public, max-age=31536000, immutable"

    # same-origin deployment (NUXT_PUBLIC_API_BASE=same-origin). Handles are
    # mutually exclusive and evaluated in file order, so they precede the SPA
    # fallback block at the end.
    handle /api/* {
        reverse_proxy $web_api_addr
    }
    handle /usr/* {
        reverse_proxy $web_api_addr
    }
    handle /adm/* {
        reverse_proxy $web_api_addr
    }

    # media with no media domain (resources.media-url empty → relative /media/...)
    handle_path /media/* {
        root * $media
        file_server
    }

    handle {
        root * $dir
        try_files {path} /index.html
        file_server
    }
}
EOF
    ;;
  *)
    error "Unknown web server kind '$kind' (nginx|caddy)"
    return 1
    ;;
  esac
}

# Compose the web server config into $tmp_dir/$pname.conf from assets/<kind>/*
# (or the built-in default for app endpoints), substituting domain + deploy-dir
# tokens: @DOMAIN@, @SRV_DIR@, @MEDIA_DIR@, @API_ADDR@, @CLIENT_MAX_BODY@ and one
# @<APP>_DIR@ per entry in apps[] (upper-cased app name).
# usage: compose_webconf <nginx|caddy> <abs_deploy_dir>   (returns 2 if all empty)
compose_webconf() {
  local kind="$1" abs_dir="$2"
  case "$kind" in nginx | caddy) ;; *)
    error "Unknown web server kind '$kind' (nginx|caddy)"
    return 1
    ;;
  esac
  resolve_webconf_vars || return 1
  local entry name path cmd out_dir ep domain fname conf_text=""
  local media_dir
  media_dir=$(resolve_media_dir "$abs_dir") || return 1
  local -A app_dir=()
  local -a eps=() sedargs=() names=()
  for entry in "${apps[@]}"; do
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    app_dir[$name]="$abs_dir/$path/$out_dir/public"
    names+=("$name")
  done
  mapfile -t eps < <(endpoints)
  for ep in "${eps[@]}"; do
    domain=$(domain_of "$ep")
    [ -n "$domain" ] || continue
    sedargs=(-e "s|@DOMAIN@|$domain|g" -e "s|@SRV_DIR@|$abs_dir|g"
      -e "s|@MEDIA_DIR@|$media_dir|g" -e "s|@API_ADDR@|$web_api_addr|g"
      -e "s|@CLIENT_MAX_BODY@|$client_max_body|g"
      -e "s|@CLIENT_MAX_BODY_CADDY@|$client_max_body_caddy|g")
    for name in "${names[@]}"; do
      sedargs+=(-e "s|@${name^^}_DIR@|${app_dir[$name]}|g")
    done
    fname="assets/$kind/$ep.conf"
    if [ -f "$fname" ]; then
      conf_text+=$(sed "${sedargs[@]}" "$fname")$'\n'
    elif [ -n "${app_dir[$ep]:-}" ]; then
      conf_text+=$(default_site "$kind" "$domain" "${app_dir[$ep]}" "$media_dir")$'\n'
    else
      error "Missing web template: $fname"
      return 1
    fi
  done
  [ -n "$conf_text" ] || {
    warn "no domain_* set in deploy.conf, skipping web config generation."
    return 2
  }
  ensure_tmp_dir || return 1
  printf '%s' "$conf_text" >"$tmp_dir/$pname.conf" || return 1
  return 0
}

# Make the deployed conf.toml production-correct. Runs on every deploy (and
# standalone via `webconf`), so a stale or append-only remote file cannot leave
# the backend in debug mode, exposing the docs route, or trusting old origins:
#   [app]       debug = false, swagger = false, nginx = true (when fronted)
#   [resources] media-url = "https://<media>" (only when domain_media is set)
#   [cors]      prd rebuilt (assets/patch-conf.awk)
# The remote file is fetched first, patched locally, then uploaded back, so the
# transform is one testable script instead of a remote quoting puzzle.
patch_conf_toml() {
  local d remote_conf media_d sites="" ep dd rc=0
  d=$(deploy_dir) || return 1
  remote_conf="$d/conf.toml"
  remote "test -f $remote_conf" || {
    warn "No remote conf.toml at $remote_conf, skipping patch."
    return 0
  }
  ensure_tmp_dir || return 1
  remote "cat $remote_conf" >"$tmp_dir/conf.toml" || return 1
  media_d=$(domain_of media) || media_d=""
  # Only site endpoints render a page, so only they belong in [cors] prd.
  while IFS= read -r ep; do
    case "$ep" in api | media) continue ;; esac
    dd=$(domain_of "$ep")
    [ -n "$dd" ] && sites+=" $dd"
  done < <(endpoints)
  local media_url="" nginx_mode=false
  [ -n "$media_d" ] && media_url="https://$media_d"
  [ "$web_server" != none ] && nginx_mode=true
  awk -v media_url="$media_url" -v sites="${sites# }" -v nginx_mode="$nginx_mode" \
    -f assets/patch-conf.awk "$tmp_dir/conf.toml" >"$tmp_dir/conf.toml.patched" || rc=$?
  if [ "$rc" -ne 0 ]; then
    error "conf.toml patch failed (see patch-conf above); fix $remote_conf and redeploy"
    return 1
  fi
  if cmp -s "$tmp_dir/conf.toml" "$tmp_dir/conf.toml.patched"; then
    info "conf.toml already production-correct (debug/swagger off, nginx flag, cors.prd)"
    return 0
  fi
  remote_util "$tmp_dir/conf.toml.patched" "$d" || return 1
  remote "mv $d/conf.toml.patched $d/conf.toml && chmod 600 $d/conf.toml" || return 1
  info "conf.toml patched (debug/swagger off, nginx flag, media-url, cors.prd)"
}

# Install & reload the web server site config for the given kind (nginx|caddy).
install_server() {
  local kind="$1" abs_dir="$2" bin rc d
  case "$kind" in
  nginx | caddy) bin="$kind" ;;
  *)
    error "Unknown web server kind '$kind' (nginx|caddy)"
    return 1
    ;;
  esac

  compose_webconf "$kind" "$abs_dir"
  rc=$?
  case "$rc" in
  0) ;;
  2) return 0 ;; # no domains configured, nothing to install
  *) return 1 ;;
  esac

  remote "command -v $bin >/dev/null 2>&1" || {
    error "$bin not installed on $ssh_target — run: sudo apt install $bin"
    return 1
  }
  d=$(deploy_dir) || return 1
  # Stage inside the deploy dir (owned by the deploy user): a predictable /tmp
  # path could be pre-created or swapped by another local account between write
  # and `sudo install`.
  remote_util "$tmp_dir/$pname.conf" "$d" || return 1
  remote "mv $d/$pname.conf $d/.webconf && chmod 600 $d/.webconf" || return 1
  remote_bash "$d" "$pname" "$bin" "$SUDO" "$remote_systemctl" "$remote_install" \
    "$remote_nginx" "$remote_caddy" "$remote_mkdir" <<'EOF' || return 1
    set -e
    D="$1"; P="$2"; BIN="$3"; SUDO="$4"; SYSTEMCTL="$5"; INSTALL="$6"
    NGINX="$7"; CADDY="$8"; MKDIR="$9"
    SRC="$D/.webconf"
    PREV="$D/.webconf.prev"
    [ -f "$SRC" ] || { echo "staged config missing: $SRC" >&2; exit 1; }

    # restore the previous file, or an empty one when this is the first install
    restore() {
      if [ -f "$1" ]; then
        $SUDO "$INSTALL" -o root -g root -m 0644 "$1" "$2"
      else
        $SUDO "$INSTALL" -o root -g root -m 0644 /dev/null "$2"
      fi
    }

    case "$BIN" in
    nginx)
      DEST="/etc/nginx/conf.d/${P}.conf"
      rm -f "$PREV"
      [ -f "$DEST" ] && cp "$DEST" "$PREV"
      $SUDO "$INSTALL" -o root -g root -m 0644 "$SRC" "$DEST"
      if out=$($SUDO "$NGINX" -t 2>&1); then
        $SUDO "$SYSTEMCTL" reload nginx
      else
        restore "$PREV" "$DEST"
        if ! out2=$($SUDO "$NGINX" -t 2>&1); then
          echo "nginx config test FAILED for ${P}.conf; ${DEST} was rolled back, so the problem is in another nginx config:" >&2
          printf '%s\n' "$out2" >&2
          exit 1
        fi
        echo "nginx config test FAILED for ${P}.conf; previous config restored" >&2
        printf '%s\n' "$out" >&2
        exit 1
      fi
      ;;
    caddy)
      DEST="/etc/caddy/conf.d/${P}.conf"
      CADDYFILE=/etc/caddy/Caddyfile
      # The site block only loads through the main Caddyfile's conf.d import.
      # That file is shared with every other site on the host, and importing the
      # same directory twice makes all site addresses ambiguous, so this deploy
      # never edits it: detect any common spelling and report the exact
      # one-time line to add when the import is missing.
      if [ ! -r "$CADDYFILE" ]; then
        echo "cannot read $CADDYFILE; check its permissions" >&2
        exit 1
      fi
      imports=$(grep -Ec '^[[:space:]]*import[[:space:]]+(/etc/caddy/conf\.d/|\.?/?conf\.d/)\*' "$CADDYFILE" || true)
      if [ "$imports" -eq 0 ]; then
        echo "$CADDYFILE does not import conf.d; add this line once and redeploy:" >&2
        echo "    import /etc/caddy/conf.d/*.conf" >&2
        exit 1
      fi
      if [ "$imports" -gt 1 ]; then
        echo "$CADDYFILE imports conf.d $imports times; every site address becomes ambiguous. Remove the duplicate import line." >&2
        exit 1
      fi
      $SUDO "$MKDIR" -p /etc/caddy/conf.d
      rm -f "$PREV"
      [ -f "$DEST" ] && cp "$DEST" "$PREV"
      $SUDO "$INSTALL" -o root -g root -m 0644 "$SRC" "$DEST"
      if out=$($SUDO "$CADDY" validate --config "$CADDYFILE" --adapter caddyfile 2>&1); then
        $SUDO "$SYSTEMCTL" reload caddy
      else
        restore "$PREV" "$DEST"
        if ! out2=$($SUDO "$CADDY" validate --config "$CADDYFILE" --adapter caddyfile 2>&1); then
          echo "caddy validate FAILED for ${P}.conf; ${DEST} was rolled back, so the problem is in the existing Caddyfile or another conf.d file:" >&2
          printf '%s\n' "$out2" >&2
          exit 1
        fi
        echo "caddy validate FAILED for ${P}.conf; previous config restored" >&2
        printf '%s\n' "$out" >&2
        exit 1
      fi
      ;;
    esac
    rm -f "$SRC" "$PREV"
EOF
  success "$bin configured & reloaded (domains: $(get_domain_list))"
}

# Install the web server site config for the current server (deploy-mode aware).
# Called after each deploy, and standalone via: ./main.sh webconf [server]
install_webconf() {
  [ "$web_server" = "none" ] && {
    info "web_server=none, skipping web config."
    return 0
  }
  local abs_dir
  resolve_remote_bins || return 1
  abs_dir=$(remote_abs_dir) || {
    error "Cannot resolve remote deploy dir."
    return 1
  }
  fetch_remote_conf || return 1
  install_server "$web_server" "$abs_dir"
}

# ./main.sh webconf [server] — install/reload web config without redeploying.
webconf() {
  select_server "$2" || return 1
  install_webconf || return 1
  patch_conf_toml || return 1
  warn "If conf.toml was patched (app.nginx/media-url), redeploy or restart the backend to apply."
}

# =============================================================================
# Configuration validation & entrypoint
# =============================================================================

# pname becomes a systemd unit name, a tmux session name and a remote dir name.
validate_pname() {
  local n="$1"
  [[ $n =~ ^[a-z0-9][a-z0-9_-]{0,62}$ ]] && return 0
  error "invalid project name '$n' (lowercase letters, digits, '_' or '-', max 63 chars)"
  return 1
}

# Restrict a repo-relative path (app dir / out_dir) to safe characters and
# forbid any '.'/'..' component, so the value stays a path under the repo when
# it is used as a remote path, a zip member and sed replacement text.
# usage: validate_relpath <label> <value>
validate_relpath() {
  local label="$1" val="$2" comp
  [[ $val =~ ^[A-Za-z0-9._/-]+$ ]] || {
    error "$label '$val' may only contain letters, digits, '.', '_', '-' and '/'"
    return 1
  }
  local IFS=/
  for comp in $val; do
    case "$comp" in
    . | ..)
      error "$label '$val' must not contain '.' or '..' components"
      return 1
      ;;
    esac
  done
  return 0
}

# Fail fast on a malformed deploy.conf: every check names the offending entry.
validate_config() {
  validate_pname "$pname" || return 1
  case "$deploy_mode" in tmux | systemctl) ;; *)
    error "deploy_mode must be 'systemctl' or 'tmux' (got '$deploy_mode')"
    return 1
    ;;
  esac
  case "$web_server" in none | nginx | caddy) ;; *)
    error "web_server must be none|nginx|caddy (got '$web_server')"
    return 1
    ;;
  esac
  case "$use_rsync" in true | false) ;; *)
    error "use_rsync must be true|false (got '$use_rsync')"
    return 1
    ;;
  esac

  local entry name path cmd out_dir user host pipes d v a key
  local -A seen=()

  [ ${#servers[@]} -gt 0 ] || {
    error "servers[] is empty"
    return 1
  }
  for entry in "${servers[@]}"; do
    pipes=$(printf '%s' "$entry" | tr -cd '|' | wc -c)
    [ "$pipes" -eq 2 ] || {
      error "servers[] entry '$entry' must be name|ssh_user|host"
      return 1
    }
    IFS='|' read -r name user host <<<"$entry"
    [ -n "$name" ] && [ -n "$user" ] && [ -n "$host" ] || {
      error "servers[] entry '$entry' has an empty field"
      return 1
    }
    case "$host" in *[[:space:]]*)
      error "server '$name' host contains whitespace"
      return 1
      ;;
    esac
    # The target is ssh "$user@$host": a user name with shell metacharacters or
    # a host with a port/colon would change what ssh connects to.
    [[ $user =~ ^[a-z_][a-z0-9_-]*$ ]] || {
      error "server '$name' ssh_user '$user' must match [a-z_][a-z0-9_-]*"
      return 1
    }
    case "$host" in
    -* | *:*)
      error "server '$name' host '$host' must be a hostname or IPv4 address (no port, no IPv6)"
      return 1
      ;;
    esac
    [[ $host =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || {
      error "server '$name' host '$host' is not a valid hostname or IPv4 address"
      return 1
    }

    key="s:$name"
    [ -z "${seen[$key]:-}" ] || {
      error "duplicate server '$name' in servers[]"
      return 1
    }
    seen[$key]=1
  done

  [ ${#apps[@]} -gt 0 ] || {
    error "apps[] is empty"
    return 1
  }
  for entry in "${apps[@]}"; do
    pipes=$(printf '%s' "$entry" | tr -cd '|' | wc -c)
    [ "$pipes" -eq 3 ] || {
      error "apps[] entry '$entry' must be name|dir|build_cmd|out_dir"
      return 1
    }
    IFS='|' read -r name path cmd out_dir <<<"$entry"
    [ -n "$name" ] && [ -n "$path" ] && [ -n "$cmd" ] && [ -n "$out_dir" ] || {
      error "apps[] entry '$entry' has an empty field"
      return 1
    }
    # The name becomes domain_<name>, @<NAME>_DIR@ and assets/<kind>/<name>.conf.
    [[ $name =~ ^[a-z0-9][a-z0-9_-]*$ ]] || {
      error "app name '$name' must match [a-z0-9][a-z0-9_-]*"
      return 1
    }
    case "$name" in api | media)
      error "app name '$name' is reserved (built-in endpoint)"
      return 1
      ;;
    esac
    case "$path" in /*)
      error "app '$name' dir must be relative to the repo root"
      return 1
      ;;
    esac
    case "$out_dir" in /*)
      error "app '$name' out_dir must be relative to its dir"
      return 1
      ;;
    esac
    # Both values end up in remote paths, sed replacement text (compose_webconf)
    # and zip member names, so restrict them and refuse anything that escapes.
    validate_relpath "app '$name' dir" "$path" || return 1
    validate_relpath "app '$name' out_dir" "$out_dir" || return 1
    local real
    real=$(realpath -m -- "$path") || {
      error "app '$name' dir cannot be resolved: $path"
      return 1
    }
    case "$real/" in
    "$PWD/"*) ;;
    *)
      error "app '$name' dir resolves outside the repo: $real"
      return 1
      ;;
    esac
    real=$(realpath -m -- "$path/$out_dir") || {
      error "app '$name' out_dir cannot be resolved: $path/$out_dir"
      return 1
    }
    case "$real/" in
    "$PWD/"*) ;;
    *)
      error "app '$name' out_dir resolves outside the repo: $real"
      return 1
      ;;
    esac
    [ -d "$path" ] || {
      error "app '$name' dir does not exist: $path"
      return 1
    }
    key="a:$name"
    [ -z "${seen[$key]:-}" ] || {
      error "duplicate app '$name' in apps[]"
      return 1
    }
    seen[$key]=1
  done

  # Every domain_* variable is an endpoint: domain_<app> for a site, domain_api
  # and domain_media for the backend/media. Iterating compgen means a new
  # domain_mgr needs no main.sh edit, and a typo is caught here.
  for v in $(compgen -A variable domain_); do
    d="${!v}"
    [ -z "$d" ] && continue
    case "$d" in *://* | */* | *[[:space:]]*)
      error "domain '$d' ($v) must be a bare hostname[:port] (no scheme or path)"
      return 1
      ;;
    esac
    [[ $d =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]+)?$ ]] || {
      error "domain '$d' ($v) is not a valid hostname[:port]"
      return 1
    }
    if [ "$web_server" = "nginx" ]; then
      case "$d" in *:*)
        error "domain '$d' ($v) carries a port; nginx site blocks listen on :80 — drop the port"
        return 1
        ;;
      esac
    fi
    case "$v" in domain_api | domain_media) continue ;; esac
    a="${v#domain_}"
    key="a:$a"
    [ -n "${seen[$key]:-}" ] || {
      error "$v is set but apps[] has no '$a' app"
      return 1
    }
  done

  local k s a
  if [ "${#app_env[@]}" -gt 0 ]; then
    for k in "${!app_env[@]}"; do
      [[ $k =~ ^([^:]+):([^:]+):([A-Z_][A-Z0-9_]*)$ ]] || {
        error "app_env key '$k' must be server:app:VAR"
        return 1
      }
      s="${BASH_REMATCH[1]}"
      a="${BASH_REMATCH[2]}"
      key="s:$s"
      [ -n "${seen[$key]:-}" ] || {
        error "app_env key '$k' references unknown server '$s'"
        return 1
      }
      key="a:$a"
      [ -n "${seen[$key]:-}" ] || {
        error "app_env key '$k' references unknown app '$a'"
        return 1
      }
    done
  fi
  return 0
}

usage() {
  C_RST="\033[0m"
  C_CMD="\033[1;36m"
  C_ARG="\033[33m"
  C_DIM="\033[2m"
  echo "Usage:"
  echo -e "  ${C_CMD}main.sh${C_RST} ${C_ARG}<command>${C_RST} <args>"
  echo ""
  echo "Commands:"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "dev" "Start/reuse local dev env (tmux, per-repo ports)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "status" "Show this repo's instance, ports, URLs (exit 0/1/2)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "stop" "Stop this repo's tmux session"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "restart" "Recreate this repo's tmux session (reuses its port slot)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "open [app|api]" "Open all apps (default), one app, or api swagger in the browser"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "tauri <usr|adm>" "Attach Tauri dev to the running dev frontend"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "docs" "Initialize/Update Swagger docs"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "lint" "Lint + format gate (Go + scripts)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "fix" "Apply gofumpt/gci formatting first"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "build" "Build backend + SDK + frontends <server>"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "deploy" "Build once, deploy to every server in servers[]"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "skip-build" "Deploy without rebuilding (checks .built-for marker)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "force-service" "Overwrite existing service file (systemctl mode)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "allow-placeholder-env" "Deploy even if the API base is still localhost/example.com"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "synconf" "Sync conf.server.toml to server <server>"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "webconf" "Install/reload nginx or caddy site config <server>"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "<server>" "Target server (default: ${servers[0]%%|*})"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "copyfile" "Copy config to local (keeps existing deploy.conf/conf.toml/conf.server.toml)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "force" "Overwrite deploy.conf/conf.toml/conf.server.toml (wipes jwt secrets)"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "servers" "List available servers/apps (see deploy.conf)"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "init" "Init project & install dependencies"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "rename" "Change the project name (keeps .git history)"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "renewal <name>" "Renew project (irreversible)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "no-backup" "Skip the git bundle + conf.toml backup (fully irreversible)"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "clean" "Clean project cache"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "serverlog" "Tail remote service log (journalctl -f) <server>"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "once" "Print once then exit"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "<lines>" "Number of lines to show (default 100)"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "push" "Commit (only if needed) & push to remote"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "sub-module" "Push web/packages/natholdallas instead"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "pull" "git pull --ff-only in every submodule"
  printf "  ${C_CMD}%-18s${C_RST}     %s\n" "initremote" "Create GitHub repo (asks public, default private), bind origin, set upstream (no push)"
  printf "  ${C_DIM}  %-16s${C_RST}         %s\n" "<name>" "Repo name (default: $pname)"
  unset C_RST C_CMD C_ARG C_DIM
}

main() {
  local m="${1:-}"
  case "$m" in
  "" | help | -h)
    usage
    return 0
    ;;
  esac
  if [ "$deploy_conf_from_template" = true ]; then
    case "$m" in
    copyfile | init) ;;
    *)
      echo "deploy.conf missing — run ./main.sh copyfile first" >&2
      return 1
      ;;
    esac
  fi
  validate_config || return 1
  current_cmd="$m"
  trap 'cleanup' EXIT
  trap 'on_interrupt' INT TERM
  case "$m" in
  dev) dev "$@" ;;
  docs) docs "$@" ;;
  lint) lint "${@:2}" ;;
  build) build "$@" ;;
  deploy) deploy "${@:2}" ;;
  synconf) synconf "$@" ;;
  webconf) webconf "$@" ;;
  copyfile) copyfile "$@" ;;
  servers) list "$@" ;;
  init) init "$@" ;;
  rename) rename "${@:2}" ;;
  renewal) renewal "${@:2}" ;;
  clean) clean "$@" ;;
  serverlog) serverlog "$@" ;;
  push) push "$@" ;;
  pull) pull "$@" ;;
  initremote) initremote "$@" ;;
  *)
    usage
    return 1
    ;;
  esac
}

# Allow `source main.sh` to load functions only (for validation/debugging) without running a command.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
