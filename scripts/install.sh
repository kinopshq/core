#!/usr/bin/env bash
# kinops Community INSTALL: the real, free install on your cluster.
#   curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh | bash -s uninstall
#     removes everything the platform created (volumes included, asks first), then $KSTACK_DIR (~/kinops, your clone)
# Before: fork https://github.com/kinopshq/core (you need push access to your fork).
# Clones YOUR fork, then runs its ./install.sh (questions on first run, commit + push, install).
# Same as: git clone <your fork> && cd <it> && ./install.sh
# Non-interactive: KSTACK_REPO, KSTACK_BRANCH, KSTACK_DOMAIN, KSTACK_EMAIL, KSTACK_IP, KSTACK_ALLOWED_IPS,
# KSTACK_CILIUM, KSTACK_CONTEXT (kubectl context, else asked: arrows + Enter), KSTACK_YES=1; GIT_USERNAME/GIT_TOKEN for a private repo. Requires kubectl, helm, git.
set -euo pipefail
UPSTREAM=https://github.com/kinopshq/core
DIR=${KSTACK_DIR:-$HOME/kinops}

# Colors: only on a terminal, honour NO_COLOR and TERM=dumb (bash 3.2 safe).
use_color() { [ -t "$1" ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; }
if use_color 1; then
  COLOR_TITLE=$'\033[1;36m' COLOR_OK=$'\033[32m' COLOR_WARN=$'\033[33m' COLOR_ERROR=$'\033[31m'
  COLOR_DIM=$'\033[2m' COLOR_RESET=$'\033[0m'
else
  COLOR_TITLE='' COLOR_OK='' COLOR_WARN='' COLOR_ERROR='' COLOR_DIM='' COLOR_RESET=''
fi
if use_color 2; then
  COLOR_FATAL=$'\033[1;31m' COLOR_STDERR_RESET=$'\033[0m'
else
  COLOR_FATAL='' COLOR_STDERR_RESET=''
fi
section() { printf '\n%s==> %s%s\n' "$COLOR_TITLE" "$*" "$COLOR_RESET"; }
ok()      { printf '  %sOK%s   %s\n' "$COLOR_OK" "$COLOR_RESET" "$*"; }
warn()    { printf '  %sWARN%s %s\n' "$COLOR_WARN" "$COLOR_RESET" "$*"; }
ko()      { printf '  %sKO%s   %s\n' "$COLOR_ERROR" "$COLOR_RESET" "$*"; }
info()    { printf '  %s%s%s\n' "$COLOR_DIM" "$*" "$COLOR_RESET"; }
die()     { printf '%s[kinops] ERROR:%s %s\n' "$COLOR_FATAL" "$COLOR_STDERR_RESET" "$*" >&2; exit 1; }
if [[ "${KSTACK_REF:-}" == v* ]]; then
  printf '%skinops%s %s· Community %s%s\n' "$COLOR_TITLE" "$COLOR_RESET" "$COLOR_DIM" "$KSTACK_REF" "$COLOR_RESET"
else
  printf '%skinops%s %s· Community%s\n' "$COLOR_TITLE" "$COLOR_RESET" "$COLOR_DIM" "$COLOR_RESET"
fi
export KSTACK_HEADER_SHOWN=1
# ---------------------------------------------------------------- kubectl context
# KSTACK_CONTEXT (alias KINOPS_CONTEXT): the kubectl context to target, asked by select_kube_context.
# Every kubectl / helm call goes through these wrappers (--context / --kube-context): the kubeconfig is never changed.
# Resolve binaries via `type -P` instead of `command`: in bash 3.2 (macOS) with `set -e`, `command <bin>`
# aborts the shell on non-zero exit even inside `if ! ...` or `... || ...`.
kubectl() {
  local bin
  bin=$(type -P kubectl) || return 127
  if [ -n "${KSTACK_CONTEXT:-}" ]; then "$bin" --context "$KSTACK_CONTEXT" "$@"; else "$bin" "$@"; fi
}
helm() {
  local bin
  bin=$(type -P helm) || return 127
  if [ -n "${KSTACK_CONTEXT:-}" ]; then "$bin" --kube-context "$KSTACK_CONTEXT" "$@"; else "$bin" "$@"; fi
}
# active_context: the context targeted (`kubectl --context X config current-context` prints the file's, not X)
active_context() {
  local bin
  if [ -n "${KSTACK_CONTEXT:-}" ]; then
    printf '%s' "$KSTACK_CONTEXT"
    return 0
  fi
  bin=$(type -P kubectl 2>/dev/null) || return 0
  printf '%s' "$("$bin" config current-context 2>/dev/null || true)"
}
# The menu runs with the terminal in raw mode: CTX_STTY = its settings before, CTX_TRAPS = the script's traps,
# CTX_LINES = menu lines on screen. ctx_restore puts all of them back (return, Ctrl+C, exit).
CTX_STTY="" CTX_TRAPS="" CTX_LINES=0
ctx_erase() {
  if [ "$CTX_LINES" -gt 0 ]; then
    printf '\033[%dA\r\033[J' "$CTX_LINES" >/dev/tty 2>/dev/null || true
    CTX_LINES=0
  fi
}
ctx_restore() {
  if [ -n "$CTX_STTY" ]; then
    stty "$CTX_STTY" </dev/tty 2>/dev/null || true
    CTX_STTY=""
    printf '\033[?25h' >/dev/tty 2>/dev/null || true
  fi
  trap - INT TERM EXIT
  eval "$CTX_TRAPS"
}
# ctx_abort CODE: q / Esc (1) or Ctrl+C (130): nothing was touched
ctx_abort() {
  ctx_erase
  ctx_restore
  printf 'Aborted: no kubectl context selected, nothing changed.\n' >&2
  exit "${1:-1}"
}
# select_kube_context ACTION (install, configure, uninstall): sets and exports KSTACK_CONTEXT.
# KSTACK_CONTEXT / KINOPS_CONTEXT already set (by you, or by try.sh / scripts/install.sh): checked, no question.
# KSTACK_YES=1 / KINOPS_YES=1, no terminal or TERM=dumb: the current context. Else a menu on /dev/tty
# (arrows or j/k, Enter = confirm, q / Esc / Ctrl+C = abort), current context pre-selected.
select_kube_context() {
  local action=${1:-install} ctx="${KSTACK_CONTEXT:-${KINOPS_CONTEXT:-}}" current line c i n sel=-1
  local key k1 k2 cols=80 size title name screen on="" dim="" off=""
  local ctxs=() list=none
  local kbin
  kbin=$(type -P kubectl) || die "kubectl not found in PATH"
  while IFS= read -r line; do
    if [ -n "$line" ]; then
      ctxs+=("$line")
    fi
  done < <("$kbin" config get-contexts -o name 2>/dev/null || true)
  current=$("$kbin" config current-context 2>/dev/null || true)
  n=${#ctxs[@]}
  if [ -n "$ctx" ]; then
    for c in ${ctxs[@]+"${ctxs[@]}"}; do
      if [ "$c" = "$ctx" ]; then
        KSTACK_CONTEXT=$ctx
        export KSTACK_CONTEXT
        if [ "${KSTACK_CONTEXT_SELECTED:-}" != 1 ]; then
          section "Target cluster"
          ok "kubectl context: $KSTACK_CONTEXT"
          export KSTACK_CONTEXT_SELECTED=1
        fi
        return 0
      fi
    done
    if [ "$n" -gt 0 ]; then
      list="${ctxs[*]}"
    fi
    die "kubectl context '$ctx' (KSTACK_CONTEXT) not found in your kubeconfig (contexts: $list)"
  fi
  if [ "$n" -eq 0 ]; then
    if [ "$action" = uninstall ]; then
      die "no kubectl contexts found in kubeconfig"
    fi
    die "no kubectl contexts found in kubeconfig.
  No Kubernetes? k3s in one minute: curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC=\"--disable traefik\" sh -"
  fi
  i=0
  for c in "${ctxs[@]}"; do
    if [ "$c" = "$current" ]; then
      sel=$i
    fi
    i=$((i + 1))
  done
  # No one to ask: the current context
  if [ -n "${KSTACK_YES:-}" ] || [ -n "${KINOPS_YES:-}" ] || [ "${TERM:-dumb}" = dumb ] \
     || ! { : </dev/tty; } 2>/dev/null || ! CTX_STTY=$(stty -g </dev/tty 2>/dev/null) || [ -z "$CTX_STTY" ]; then
    CTX_STTY=""
    if [ "$sel" -lt 0 ]; then
      die "no current kubectl context: set KSTACK_CONTEXT to one of: ${ctxs[*]}"
    fi
    KSTACK_CONTEXT=$current
    export KSTACK_CONTEXT
    if [ "${KSTACK_CONTEXT_SELECTED:-}" != 1 ]; then
      section "Target cluster"
      ok "kubectl context: $KSTACK_CONTEXT"
      export KSTACK_CONTEXT_SELECTED=1
    fi
    return 0
  fi
  if [ "$sel" -lt 0 ]; then
    sel=0
  fi
  case "$action" in
    uninstall) title="Uninstall kinops from which kubectl context?" ;;
    *) title="Install kinops into which kubectl context?" ;;
  esac
  if [ -z "${NO_COLOR:-}" ]; then
    on=$'\033[1;36m' dim=$'\033[2m' off=$'\033[0m'
  fi
  size=$(stty size </dev/tty 2>/dev/null) || size=""
  if [ "${size##* }" -gt 20 ] 2>/dev/null; then
    cols=${size##* }
  fi
  CTX_TRAPS=$(trap -p INT TERM EXIT)
  trap 'ctx_abort 130' INT TERM
  trap 'ctx_erase; ctx_restore' EXIT
  stty -echo -icanon min 1 time 0 </dev/tty
  printf '\033[?25l' >/dev/tty
  while :; do
    # One screen line per context (a wrapped line would break the redraw): long names are cut
    screen="${on}?${off} ${title}"$'\033[K\n'
    i=0
    for c in "${ctxs[@]}"; do
      name=$c
      if [ "${#name}" -gt $(( cols - 16 )) ]; then
        name="${name:0:$(( cols > 24 ? cols - 19 : 5 ))}..."
      fi
      if [ "$c" = "$current" ]; then
        name="$name ${dim}(current)${off}"
      fi
      if [ "$i" -eq "$sel" ]; then
        screen+="  ${on}> ${name}${off}"$'\033[K\n'
      else
        screen+="    ${name}"$'\033[K\n'
      fi
      i=$((i + 1))
    done
    screen+="  ${dim}up/down or j/k: move, Enter: confirm, q / Esc: abort${off}"$'\033[K\n'
    ctx_erase
    printf '%s' "$screen" >/dev/tty
    CTX_LINES=$(( n + 2 ))
    # One byte with dd, not `read -rsn1`: on Ctrl+C bash's read puts back the termios it saved (already raw)
    # after the INT trap restored ours. The trailing x keeps a newline / CR that $(...) would strip.
    key=$(LC_ALL=C dd bs=1 count=1 2>/dev/null </dev/tty; printf x)
    key=${key%x}
    case "$key" in
      "") ctx_abort 1 ;;   # end of input on the terminal
      $'\n'|$'\r') break ;;   # Enter
      k|K) sel=$(( (sel + n - 1) % n )) ;;
      j|J) sel=$(( (sel + 1) % n )) ;;
      q|Q) ctx_abort 1 ;;
      $'\003') ctx_abort 130 ;;
      $'\033')
        # Arrow = ESC [ A/B (CSI) or ESC O A/B (SS3); ESC alone = abort. dd honours the 0.1 s termios timeout
        # (time 1); `read -t 0.1` needs bash 4.
        stty -echo -icanon min 0 time 1 </dev/tty
        k1=$(LC_ALL=C dd bs=1 count=1 2>/dev/null </dev/tty) || k1=""
        k2=""
        if [ -n "$k1" ]; then
          k2=$(LC_ALL=C dd bs=1 count=1 2>/dev/null </dev/tty) || k2=""
        fi
        stty -echo -icanon min 1 time 0 </dev/tty
        case "$k1$k2" in
          "[A"|OA) sel=$(( (sel + n - 1) % n )) ;;
          "[B"|OB) sel=$(( (sel + 1) % n )) ;;
          "") ctx_abort 1 ;;
        esac
        ;;
    esac
  done
  ctx_erase
  ctx_restore
  KSTACK_CONTEXT=${ctxs[$sel]}
  export KSTACK_CONTEXT
  if [ "${KSTACK_CONTEXT_SELECTED:-}" != 1 ]; then
    section "Target cluster"
    ok "kubectl context: $KSTACK_CONTEXT"
    export KSTACK_CONTEXT_SELECTED=1
  fi
}

# can_prompt: is there a terminal to ask questions on (also true under curl | bash)?
can_prompt() { { : </dev/tty; } 2>/dev/null; }
# ask CURRENT "Question" DEFAULT: prints the answer on stdout, the question goes to the terminal (stderr).
# No question if CURRENT is set, with KSTACK_YES=1 or without a terminal: prints CURRENT, else DEFAULT.
ask() {
  local current=$1 question=$2 default=$3 answer=""
  if [ -n "$current" ] || [ -n "${KSTACK_YES:-}" ] || ! can_prompt; then
    printf '%s' "${current:-$default}"
    return 0
  fi
  read -r -p "  $question [${default:-none}]: " answer </dev/tty || true
  printf '%s' "${answer:-$default}"
}
# Our public repo (and its former names): a real install needs your own fork.
# Same list in install.sh (this script runs through curl | bash, it cannot share code with it).
is_public_repo() {
  case "$1" in
    *kinopshq/core*|*kien-stack/core*|*kien-stack/essential*|*dedsxc/kien-stack-essential*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------- prerequisites
# Silent on success: install.sh prints the single "Pre-flight checks" block (tools, cluster, DNS, TLS...).
for tool in kubectl helm git; do
  type -P "$tool" >/dev/null \
    || die "$tool is required (https://helm.sh/docs/intro/install, https://kubernetes.io/docs/tasks/tools)"
done
if ! command -v yq >/dev/null; then
  mkdir -p "$DIR/.bin"
  export PATH="$DIR/.bin:$PATH"
  if ! command -v yq >/dev/null; then
    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    arch=$(uname -m)
    case $arch in
      x86_64) arch=amd64 ;;
      aarch64|arm64) arch=arm64 ;;
    esac
    info "fetching yq ($os/$arch)"
    curl -fsSL "https://github.com/mikefarah/yq/releases/latest/download/yq_${os}_${arch}" -o "$DIR/.bin/yq"
    chmod +x "$DIR/.bin/yq"
    ok "yq ready"
  fi
fi

# Where it goes, before touching anything: pick the kubectl context (Enter = confirm; KINOPS_YES=1 or KSTACK_YES=1:
# the current one). Exported: install.sh uses it without asking again. Uninstall still asks before deleting.
if [ "${1:-}" = uninstall ]; then
  select_kube_context uninstall
else
  select_kube_context install
fi
if ! kubectl version --request-timeout=10s >/dev/null 2>&1; then
  if [ "${1:-}" = uninstall ]; then
    die "no reachable cluster in kubectl context $(active_context)"
  fi
  die "no reachable cluster in kubectl context $(active_context).
  No Kubernetes? k3s in one minute: curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC=\"--disable traefik\" sh -"
fi

SRC="$DIR/repo"
if [ "${1:-}" = uninstall ]; then
  # The platform first (your clone's install.sh if any, else ours; it asks first), then $DIR
  tmp=""
  if [ ! -f "$SRC/install.sh" ]; then
    tmp=$(mktemp -d)
    git clone -q --depth 1 "${KSTACK_SOURCE:-$UPSTREAM}" "$tmp"
    SRC=$tmp
  fi
  bash "$SRC/install.sh" uninstall
  if [ -n "$tmp" ]; then
    rm -rf -- "$tmp"
  fi
  [ -d "$DIR" ] || exit 0
  info "removing $DIR"
  case "$DIR" in
    ""|/|"$HOME"|"$HOME/") die "refusing to delete $DIR" ;;
  esac
  # Your clone: do not lose work that is not in your fork yet
  changes=""
  if [ -d "$DIR/repo/.git" ]; then
    changes=$(git -C "$DIR/repo" status --porcelain; git -C "$DIR/repo" log --oneline --branches --not --remotes)
  fi
  if [ -n "$changes" ]; then
    warn "$DIR/repo has changes that are not in your fork:"
    printf '%s\n' "$changes" | sed 's/^/    /'
    case "$(ask "${KSTACK_YES:+yes}" "Delete $DIR anyway? yes/no" no)" in
      y|Y|yes) ;;
      *) info "kept $DIR"; exit 0 ;;
    esac
  fi
  cd /
  rm -rf -- "$DIR"
  ok "deleted $DIR"
  exit 0
fi

# ---------------------------------------------------------------- your fork
section "Fork"
KSTACK_REPO=$(ask "${KSTACK_REPO:-}" "Your fork of kinopshq/core, HTTPS URL" "")
if [ -z "$KSTACK_REPO" ]; then
  die "a GitOps repo is required: fork $UPSTREAM first (or run https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh for a demo)"
fi
if is_public_repo "$KSTACK_REPO"; then
  die "that is our public repo: use your fork (or try.sh for a demo)"
fi
case "$KSTACK_REPO" in
  *.git) ;;
  *) KSTACK_REPO="$KSTACK_REPO.git" ;;
esac
KSTACK_BRANCH=$(ask "${KSTACK_BRANCH:-}" "Branch ArgoCD tracks" main)
export KSTACK_REPO KSTACK_BRANCH

# Your fork, on your machine (a normal clone: you can edit and push from it later)
auth=()
if [ -n "${GIT_TOKEN:-}" ]; then
  auth=(-c "http.extraheader=Authorization: Basic $(printf '%s:%s' "${GIT_USERNAME:-git}" "$GIT_TOKEN" | base64 | tr -d '\n')")
fi
# ${auth[@]+...}: expands to nothing when auth is empty (bash 3.2 + set -u)
if [ -d "$SRC/.git" ]; then
  git -C "$SRC" ${auth[@]+"${auth[@]}"} pull -q --ff-only origin "$KSTACK_BRANCH" \
    || die "cannot update $SRC (local changes?)"
else
  mkdir -p "$DIR"
  git ${auth[@]+"${auth[@]}"} clone -q -b "$KSTACK_BRANCH" "$KSTACK_REPO" "$SRC" \
    || die "cannot clone $KSTACK_REPO ($KSTACK_BRANCH)"
fi
if [ ! -f "$SRC/install.sh" ] || [ ! -f "$SRC/cluster.yaml" ]; then
  die "$KSTACK_REPO does not look like a kinopshq/core fork (no install.sh / cluster.yaml)"
fi
info "your fork: $SRC (edit, commit, push: ArgoCD applies it; rerun: cd $SRC && ./install.sh)"
exec bash "$SRC/install.sh" "$@"
