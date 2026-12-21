#!/usr/bin/env bash
# kinops Community installer (free, Apache-2.0). Run it from a clone of YOUR fork (or curl .../scripts/install.sh | bash).
# First run (cluster.yaml still on example.com) asks a few questions, writes cluster.yaml + trusted-ips.yaml + argocd/, commits and pushes.
#   ./install.sh             configure if needed, then install (default)
#   ./install.sh configure   ask the questions again, commit, push, install
#   ./install.sh doctor      check the cluster and the repo
#   ./install.sh uninstall   remove, through ArgoCD, what kinops created, volumes included (asks first;
#                            keeps CRDs and the namespaces kinops did not create)
#   ./install.sh password argocd|infisical|grafana   print a login (once its app is deployed)
#   ./install.sh first-app   deploy your own image (also asked at the end of the install)
# KSTACK_VERBOSE=1 shows every step in detail.
# Everything it uses is in Git, nothing is generated:
#   cluster.yaml             your settings (domain, TLS...), passed to every chart
#   trusted-ips.yaml         IPs/CIDRs allowed to reach HTTPS routes on the Gateway
#   argocd/app-of-apps.yaml  the repo/branch ArgoCD follows (same URL in argocd/applications/*/appset.yaml)
#   argocd/applications/platform/appset.yaml   components + namespace: comment out an entry to disable it
# After that, ArgoCD applies whatever you push.
# Non-interactive: KSTACK_CONTEXT (kubectl context; else install/configure/uninstall ask: arrows + Enter), KSTACK_DOMAIN,
# KSTACK_EMAIL, KSTACK_IP, KSTACK_ALLOWED_IPS, KSTACK_CILIUM, KSTACK_YES=1 (KSTACK_REPO/KSTACK_BRANCH: default = this clone).
# First app: KSTACK_FIRST_APP=y KSTACK_APP_IMAGE=repo/image:tag [KSTACK_APP_PORT KSTACK_APP_NAME KSTACK_APP_ROUTE=y|n KSTACK_APP_HOST].
# Optional environment variables (secrets, never stored in Git):
#   GIT_USERNAME / GIT_TOKEN          private GitOps repo (HTTPS)
#   DNS01_API_TOKEN                   if global.tls.issuer=letsencrypt-dns01
#   EXTERNAL_DNS_API_TOKEN            if the external-dns component is enabled
#
# What `./install.sh` (install) does, in order:
#   1. setup              first run only: questions, write cluster.yaml + trusted-ips.yaml + argocd/, commit and push
#   2. doctor             checks: tools, cluster, Git repo, domain, TLS
#   3. bootstrap_secrets  the secrets ArgoCD cannot create (DNS01 / external-dns API tokens)
#   4. internal_dns       sslip.io / nip.io: CoreDNS resolves *.<domain> to Envoy Gateway inside the cluster
#   5. cilium             only if the cilium component is enabled (CNI, before everything else)
#   6. argocd             Helm install of ArgoCD; ArgoCD then manages itself from Git
#   7. app-of-apps        Git credential (if GIT_TOKEN), then the root Application: ArgoCD deploys every component
#   8. wait_apps          each app's status until all are Synced/Healthy
#   9. summary            URLs and logins (saved to kstack-access.txt, no passwords)
#  10. first_app          optional: your image in helm/apps/<name>/, pushed, deployed by ArgoCD
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONFIG="$ROOT/cluster.yaml"
TRUSTED_IPS="$ROOT/trusted-ips.yaml"
APP="$ROOT/argocd/app-of-apps.yaml"
APPSET="$ROOT/argocd/applications/platform/appset.yaml"
PACK=community
CMD=install
ARGOCD_TIMEOUT=${ARGOCD_TIMEOUT:-0}   # seconds to wait for the apps, 0 = until ready
MIN_MEMORY_GI=3                       # doctor warns below this allocatable memory (all nodes)

# Colors: only on a terminal, honour NO_COLOR and TERM=dumb (bash 3.2 safe).
# COLOR_* are for stdout; COLOR_FATAL / COLOR_PROMPT / COLOR_STDERR_RESET for stderr (errors, questions).
use_color() { [ -t "$1" ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; }
if use_color 1; then
  COLOR_TITLE=$'\033[1;36m' COLOR_OK=$'\033[32m' COLOR_WARN=$'\033[33m' COLOR_ERROR=$'\033[31m'
  COLOR_DIM=$'\033[2m' COLOR_BOLD=$'\033[1m' COLOR_RESET=$'\033[0m'
else
  COLOR_TITLE='' COLOR_OK='' COLOR_WARN='' COLOR_ERROR='' COLOR_DIM='' COLOR_BOLD='' COLOR_RESET=''
fi
if use_color 2; then
  COLOR_FATAL=$'\033[1;31m' COLOR_PROMPT=$'\033[1;36m' COLOR_STDERR_RESET=$'\033[0m'
else
  COLOR_FATAL='' COLOR_PROMPT='' COLOR_STDERR_RESET=''
fi
# TTY=1: stdout is a terminal, the install redraws lines in place
TTY=""
if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then
  TTY=1
fi

# BUSY_LINE=1: a "busy" line is on screen without its newline; the next message replaces it.
# BUSY_PID: the background timer redrawing the busy line; STEP_START: when the current step began ($SECONDS).
BUSY_LINE="" BUSY_PID="" STEP_START=""
verbose() { [ -n "${KSTACK_VERBOSE:-}" ]; }
# duration SECONDS: "42 s" or "2 min 05 s"
duration() {
  if [ "$1" -lt 60 ]; then
    printf '%s s' "$1"
  else
    printf '%s min %02d s' $(( $1 / 60 )) $(( $1 % 60 ))
  fi
}
clear_busy_line() {
  if [ -n "$BUSY_PID" ]; then
    kill "$BUSY_PID" 2>/dev/null || true
    wait "$BUSY_PID" 2>/dev/null || true
    BUSY_PID=""
  fi
  if [ -n "$BUSY_LINE" ]; then
    printf '\r\033[K'
    BUSY_LINE=""
  fi
}
section() {
  clear_busy_line
  printf '\n%s==> %s%s\n' "$COLOR_TITLE" "$*" "$COLOR_RESET"
}
ok() {
  clear_busy_line
  printf '  %sOK%s   %s\n' "$COLOR_OK" "$COLOR_RESET" "$*"
}
warn() {
  clear_busy_line
  printf '  %sWARN%s %s\n' "$COLOR_WARN" "$COLOR_RESET" "$*"
}
ko() {
  clear_busy_line
  printf '  %sKO%s   %s\n' "$COLOR_ERROR" "$COLOR_RESET" "$*"
}
info() {
  clear_busy_line
  printf '  %s%s%s\n' "$COLOR_DIM" "$*" "$COLOR_RESET"
}
die() {
  clear_busy_line
  printf '%s[kinops] ERROR:%s %s\n' "$COLOR_FATAL" "$COLOR_STDERR_RESET" "$*" >&2
  exit 1
}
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

# busy NAME TEXT: shown while a step runs, with a live timer (terminal only)
# step NAME TEXT: the step's final line, with its duration when busy started it
busy() {
  STEP_START=$SECONDS
  [ -n "$TTY" ] || return 0
  clear_busy_line
  local start=$SECONDS name=$1 text=${2:-} label
  label="${name}${text:+: $text}"
  printf '  %s...%s  %s' "$COLOR_DIM" "$COLOR_RESET" "$label"
  BUSY_LINE=1
  (
    # stops by itself if the installer is gone (Ctrl+C, error)
    while sleep 1 && kill -0 "$$" 2>/dev/null; do
      printf '\r\033[K  %s...%s  %s %s%s%s' "$COLOR_DIM" "$COLOR_RESET" "$label" \
        "$COLOR_DIM" "$(duration $(( SECONDS - start )))" "$COLOR_RESET"
    done
  ) &
  BUSY_PID=$!
}
step() {
  clear_busy_line
  local took="" name=$1 text=${2:-}
  if [ -n "$STEP_START" ]; then
    took=" ${COLOR_DIM}($(duration $(( SECONDS - STEP_START ))))${COLOR_RESET}"
    STEP_START=""
  fi
  printf '  %sOK%s   %s%s\n' "$COLOR_OK" "$COLOR_RESET" "${name}${text:+: $text}" "$took"
}
version() {
  local v
  v=$(sed -n 's/^## \[\{0,1\}\([0-9][0-9.]*\).*/v\1/p' "$ROOT/CHANGELOG.md" 2>/dev/null | head -1) || v=""
  [ -n "$v" ] || v=$(git -C "$ROOT" describe --tags --abbrev=0 2>/dev/null || true)
  printf '%s' "$v"
}
header() {
  if [ "${KSTACK_HEADER_SHOWN:-}" = 1 ]; then
    return 0
  fi
  local v
  v=$(version)
  printf '%skinops%s %s· Community%s%s\n' "$COLOR_TITLE" "$COLOR_RESET" "$COLOR_DIM" "${v:+ ${v}}" "$COLOR_RESET"
}
# How to run this installer from the user's shell (try.sh / scripts/install.sh set KSTACK_PWD)
self_cmd() {
  local dir=$ROOT
  if [ "${KSTACK_PWD:-$PWD}" = "$ROOT" ]; then
    printf '%s' ./install.sh
    return 0
  fi
  # shellcheck disable=SC2088 # a literal ~ on purpose: only displayed, never expanded
  case "$dir" in
    "$HOME"/*) dir="~${dir#"$HOME"}" ;;
  esac
  printf '%s' "cd $dir && ./install.sh"
}

# Our public repo (and its former names): a real install needs your own fork.
# Same list in scripts/install.sh (it runs through curl | bash, it cannot share code with this file).
is_public_repo() {
  case "$1" in
    *kinopshq/core*|*kien-stack/core*|*kien-stack/essential*|*dedsxc/kien-stack-essential*) return 0 ;;
    *) return 1 ;;
  esac
}

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    doctor|install|configure|uninstall|first-app)
      CMD=$1
      ;;
    password)
      CMD=password
      PW_APP=${2:-}
      [ $# -lt 2 ] || shift
      ;;
    --pack)
      case "${2:-}" in
        "$PACK"|essential) ;;
        *) die "this repo installs the $PACK pack" ;;
      esac
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      die "unknown argument: $1"
      ;;
  esac
  shift
done

cfg()  { yq -r "$1 // \"\"" "$CONFIG"; }
repo() { yq -r '.spec.source.repoURL' "$APP"; }
rev()  { yq -r '.spec.source.targetRevision' "$APP"; }

# macOS has no `timeout` nor `base64 -w0` (GNU): portable equivalents
run_timeout() {
  local seconds=$1
  shift
  if command -v timeout >/dev/null; then
    timeout "$seconds" "$@"
  elif command -v gtimeout >/dev/null; then
    gtimeout "$seconds" "$@"
  else
    "$@"
  fi
}
b64() { base64 | tr -d '\n'; }

# Merged & deduplicated trustedIPs.allowed (trusted-ips.yaml) + legacy global.platformAccess.allowedIPs (cluster.yaml), comma-separated
allowed_ips() {
  local raw="" legacy="" item out="" nl=$'\n'
  if [ -f "$TRUSTED_IPS" ]; then
    raw=$(yq -r '.trustedIPs.allowed // [] | map(select(. != null)) | .[]' "$TRUSTED_IPS" 2>/dev/null || true)
  fi
  if [ -f "$CONFIG" ]; then
    legacy=$(yq -r '.global.platformAccess.allowedIPs // [] | map(select(. != null)) | .[]' "$CONFIG" 2>/dev/null || true)
    if [ -n "$legacy" ]; then
      raw="${raw:+$raw$nl}$legacy"
    fi
  fi
  while IFS= read -r item; do
    item=$(printf '%s' "$item" | tr -d '[:space:]')
    [ -n "$item" ] || continue
    if [[ ",$out," != *",$item,"* ]]; then
      out="${out:+$out,}$item"
    fi
  done <<<"$raw"
  printf '%s' "$out"
}

# validate_ip_or_cidr VALUE: 0 if VALUE is a valid IPv4/IPv6 address or CIDR, 1 otherwise (bash 3.2 safe).
validate_ip_or_cidr() {
  local entry=$1 addr prefix="" re_ipv4 re_ipv6 re_num o1 o2 o3 o4
  re_ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
  re_ipv6='^[0-9A-Fa-f:]+$'
  re_num='^(0|[1-9][0-9]{0,2})$'
  if [[ "$entry" == */* ]]; then
    addr=${entry%%/*}
    prefix=${entry#*/}
    if [[ "$prefix" == */* ]] || ! [[ "$prefix" =~ $re_num ]]; then
      return 1
    fi
  else
    addr=$entry
  fi
  if [[ "$addr" =~ $re_ipv4 ]]; then
    IFS=. read -r o1 o2 o3 o4 <<<"$addr"
    if ! [[ "$o1" =~ $re_num ]] || ! [[ "$o2" =~ $re_num ]] || ! [[ "$o3" =~ $re_num ]] || ! [[ "$o4" =~ $re_num ]]; then
      return 1
    fi
    if [ "$((10#$o1))" -gt 255 ] || [ "$((10#$o2))" -gt 255 ] || [ "$((10#$o3))" -gt 255 ] || [ "$((10#$o4))" -gt 255 ]; then
      return 1
    fi
    if [ -n "$prefix" ] && [ "$((10#$prefix))" -gt 32 ]; then
      return 1
    fi
    return 0
  fi
  if [[ "$addr" =~ $re_ipv6 ]] && [[ "$addr" == *:* ]] && [[ "$addr" != *:::* ]]; then
    if [[ "$addr" == :* && "$addr" != ::* ]]; then
      return 1
    fi
    if [[ "$addr" == *: && "$addr" != *:: ]]; then
      return 1
    fi
    local stripped=${addr//::/}
    if [ "$(( ${#addr} - ${#stripped} ))" -gt 2 ]; then
      return 1
    fi
    local parts=() part count=0 re_hex='^[0-9A-Fa-f]{1,4}$'
    IFS=: read -ra parts <<<"$addr"
    for part in ${parts[@]+"${parts[@]}"}; do
      if [ -z "$part" ]; then
        continue
      fi
      [[ "$part" =~ $re_hex ]] || return 1
      count=$((count + 1))
    done
    if [[ "$addr" == *::* ]]; then
      [ "$count" -le 7 ] || return 1
    else
      [ "$count" -eq 8 ] || return 1
    fi
    if [ -n "$prefix" ] && [ "$((10#$prefix))" -gt 128 ]; then
      return 1
    fi
    return 0
  fi
  return 1
}

# validate_trusted_ips_list RAW: prints normalized comma-separated IP/CIDR list (empty for "none"),
# or returns 1 and prints the first invalid token on stderr.
validate_trusted_ips_list() {
  local raw=$1 cleaned out="" item
  cleaned=$(printf '%s' "$raw" | tr -d '[:space:]')
  case "$cleaned" in
    ""|none|NONE|None)
      printf ''
      return 0
      ;;
  esac
  local items=()
  IFS=, read -ra items <<<"$cleaned"
  for item in ${items[@]+"${items[@]}"}; do
    [ -n "$item" ] || continue
    if ! validate_ip_or_cidr "$item"; then
      printf '%s' "$item" >&2
      return 1
    fi
    out="${out:+$out,}$item"
  done
  printf '%s' "$out"
}

# detect_trusted_ips [NODE_IP]: public IP (/32 or /128) + local RFC1918 /24 when applicable.
detect_trusted_ips() {
  local node_ip=${1:-} public="" detected="" private lan
  public=$(curl -fsSL --max-time 4 https://api.ipify.org 2>/dev/null || true)
  public=$(printf '%s' "$public" | tr -d '[:space:]')
  if [ -n "$public" ] && [[ "$public" != */* ]] && validate_ip_or_cidr "$public"; then
    case "$public" in
      0.0.0.0|::|::1|127.*) ;;
      *:*) detected="$public/128" ;;
      *)   detected="$public/32" ;;
    esac
  fi
  private='^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)'   # in a variable: bash 3.2 cannot parse ( ) inline
  if [[ "$node_ip" != */* ]] && [[ "$node_ip" =~ $private ]] && validate_ip_or_cidr "$node_ip"; then
    lan="${node_ip%.*}.0/24"
    if [ -z "$detected" ]; then
      detected="$lan"
    elif [[ ",$detected," != *",$lan,"* ]]; then
      detected="$detected,$lan"
    fi
  fi
  printf '%s' "$detected"
}

# Components ArgoCD will deploy: the entries of the platform ApplicationSet list, + helm/apps/*.
enabled_components() {
  local d
  yq -r '.spec.generators[0].list.elements[].app' "$APPSET"
  for d in "$ROOT"/helm/apps/*/; do
    if [ -d "$d" ]; then
      basename "$d"
    fi
  done
  return 0
}
# component_enabled NAME "<components>": is NAME in the list (one per line, from enabled_components)?
component_enabled() { grep -qx "$1" <<<"$2"; }
# k3s (and some distros) already run a metrics-server in kube-system with an immutable selector.
foreign_metrics_server() {
  local selector
  selector=$(kubectl -n kube-system get deploy metrics-server \
    -o jsonpath='{.spec.selector.matchLabels.k8s-app}' 2>/dev/null) || true
  [ -n "$selector" ]
}
# Sum of the allocatable memory of all nodes, in Gi (rounded down).
# kubectl prints one value per node: "16318504Ki", "15Gi", "2048Mi" or plain bytes.
allocatable_memory_gi() {
  kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.memory}{"\n"}{end}' \
    | awk '
        /Ki$/ { total += $1 / 1048576; next }
        /Mi$/ { total += $1 / 1024; next }
        /Gi$/ { total += $1; next }
              { total += $1 / 1073741824 }
        END   { print int(total) }'
}

git_ls_remote() {
  local url=$1 ref=${2:-HEAD}
  if [ -n "${GIT_TOKEN:-}" ]; then
    GIT_TERMINAL_PROMPT=0 run_timeout 30 git -c credential.helper= \
      -c "http.extraheader=Authorization: Basic $(printf '%s:%s' "${GIT_USERNAME:-git}" "$GIT_TOKEN" | b64)" \
      ls-remote "$url" "$ref"
  else
    GIT_TERMINAL_PROMPT=0 run_timeout 30 git -c credential.helper= ls-remote "$url" "$ref"
  fi
}

# Gateway API CRDs already installed by the distribution (k3s, RKE2, AKS, GKE...): kinops can leave them alone.
gateway_crds_check() {
  local crd version owner
  [ "$(yq -r '."gateway-crds-helm".crds.gatewayAPI.enabled' "$CONFIG")" != false ] || return 0
  if ! crd=$(kubectl get crd gateways.gateway.networking.k8s.io -o json 2>/dev/null); then
    ok "Gateway API CRDs: installed by kinops"
    return 0
  fi
  # Already ours (installed by the envoy-gateway component through ArgoCD): nothing to say
  case "$(yq -r '.metadata.annotations."argocd.argoproj.io/tracking-id" // ""' <<<"$crd")" in
    envoy-gateway:*) return 0 ;;
  esac
  version=$(yq -r '.metadata.annotations."gateway.networking.k8s.io/bundle-version" // "?"' <<<"$crd")
  owner=$(yq -r '.metadata.annotations."meta.helm.sh/release-name"
    // .metadata.labels."app.kubernetes.io/managed-by" // ""' <<<"$crd")
  warn "Gateway API CRDs $version already on this cluster${owner:+ ($owner)}. To keep them and skip ours, add to $CONFIG:
     gateway-crds-helm: {crds: {gatewayAPI: {enabled: false}}}"
}

# ---------------------------------------------------------------- doctor
doctor() {
  local fail=0 tool comps
  comps=$(enabled_components)
  section "Pre-flight checks"
  for tool in kubectl helm git yq; do
    if type -P "$tool" >/dev/null 2>&1; then
      ok "$tool found"
    else
      ko "$tool not found in PATH"
      fail=1
    fi
  done
  if [ "$fail" -ne 0 ]; then
    ko "missing tools"
    return 1
  fi

  # Cluster
  local ctx kver
  ctx=$(active_context)
  if kubectl version --request-timeout=10s >/dev/null 2>&1; then
    kver=$(kubectl version -o json 2>/dev/null | yq -r '.serverVersion.gitVersion // ""' 2>/dev/null || true)
    ok "cluster reachable (context: ${ctx:-?}${kver:+, $kver})"
  else
    ko "cluster unreachable (context: ${ctx:-none})"
    fail=1
  fi
  if [ "$fail" -eq 0 ]; then
    if kubectl auth can-i '*' '*' --all-namespaces >/dev/null 2>&1; then
      ok "cluster-admin rights"
    else
      ko "cluster-admin rights required"
      fail=1
    fi
    local mem
    mem=$(allocatable_memory_gi)
    if [ "$mem" -ge "$MIN_MEMORY_GI" ]; then
      ok "allocatable memory: ${mem} Gi"
    else
      warn "allocatable memory ${mem} Gi: >= 6 GB recommended"
    fi
    if component_enabled metrics-server "$comps" && foreign_metrics_server; then
      ko "this cluster already runs a metrics-server: remove the metrics-server entry in $APPSET"
      fail=1
    fi
    if component_enabled cilium "$comps" && ! kubectl -n kube-system get ds cilium >/dev/null 2>&1; then
      # Another CNI already running? Look for its pods by name.
      local cni
      cni=$(kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
        | grep -Eo '^(kindnet|flannel|kube-flannel|calico|canal|weave|kube-router|aws-node|antrea)' | head -1 || true)
      if [ -n "$cni" ]; then
        ko "cilium is enabled but this cluster already has a CNI ($cni): remove the cilium entry in $APPSET again"
        fail=1
      else
        ok "no CNI found: Cilium will be installed"
      fi
    fi
    gateway_crds_check
    namespaces_check || fail=1
  fi

  # Git repo followed by ArgoCD
  local r
  r=$(repo)
  if [ -z "${KSTACK_DEMO:-}" ] && is_public_repo "$r"; then
    warn "$APP still points to our public repo: put your fork's URL there (and in $ROOT/argocd/applications/*/appset.yaml)"
  fi
  if grep -rq "repoURL: $r" "$ROOT"/argocd/applications/*/appset.yaml \
     && [ "$(grep -rh 'repoURL:' "$ROOT"/argocd/applications/*/appset.yaml | sort -u | wc -l)" -eq 1 ]; then
    ok "ApplicationSets follow the same repo as app-of-apps"
  else
    ko "$ROOT/argocd/applications/*/appset.yaml must use the same repoURL as $APP ($r)"
    fail=1
  fi
  if git_ls_remote "$r" >/dev/null 2>&1; then
    ok "Git repo reachable: $r ($(rev))"
  else
    ko "Git repo unreachable: $r (private repo? set GIT_USERNAME/GIT_TOKEN)"
    fail=1
  fi

  # ArgoCD deploys what is in Git, not this folder: local edits must be committed and pushed
  # try.sh (demo) edits cluster.yaml / argocd/ locally on purpose and pins our public release: skip the Git checks
  if [ -n "${KSTACK_DEMO:-}" ]; then
    ok "demo mode: local settings, ArgoCD follows the public release"
  elif git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [ -n "$(git -C "$ROOT" status --porcelain -- cluster.yaml trusted-ips.yaml argocd helm 2>/dev/null)" ]; then
      ko "uncommitted changes in $ROOT (cluster.yaml, trusted-ips.yaml, argocd/, helm/): ArgoCD only sees Git. Commit and push them: git -C $ROOT add cluster.yaml trusted-ips.yaml argocd helm && git -C $ROOT commit -m 'my settings' && git -C $ROOT push"
      fail=1
    else
      local remote_sha head_sha
      remote_sha=$(git_ls_remote "$r" "refs/heads/$(rev)" 2>/dev/null \
        | awk -v b="refs/heads/$(rev)" '$2==b{print $1}')
      head_sha=$(git -C "$ROOT" rev-parse HEAD)
      if [ -n "$remote_sha" ] && [ "$remote_sha" != "$head_sha" ]; then
        if git -C "$ROOT" merge-base --is-ancestor "$remote_sha" HEAD 2>/dev/null; then
          ko "local commits not pushed to $r ($(rev)): ArgoCD only sees Git. Run: git -C $ROOT push"
          fail=1
        else
          warn "$r ($(rev)) differs from this folder: ArgoCD will deploy what is in Git"
        fi
      fi
    fi
  fi

  # Domain and TLS
  local domain
  domain=$(cfg .global.domain)
  if [ -z "$domain" ] || [ "$domain" = example.com ]; then
    ko "set global.domain in $CONFIG (no domain? <node-ip>.sslip.io)"
    fail=1
  elif getent hosts "argocd.$domain" >/dev/null 2>&1; then
    ok "DNS: argocd.$domain -> $(getent hosts "argocd.$domain" | awk '{print $1; exit}')"
  else
    case "$domain" in
      *.sslip.io|*.nip.io) ;;   # hosts_hint gives the /etc/hosts line at the end
      *) warn "argocd.$domain does not resolve (fine if external-dns will create it; otherwise create *.$domain)" ;;
    esac
  fi

  case "$(cfg .global.tls.issuer)" in
    letsencrypt-dns01)
      if [ -n "${DNS01_API_TOKEN:-}" ] \
         || kubectl -n cert-manager get secret "$(cfg .global.tls.dns01.secretName)" >/dev/null 2>&1; then
        ok "DNS01 token"
      else
        ko "DNS01_API_TOKEN required"
        fail=1
      fi
      ;;
    letsencrypt-http01)
      warn "HTTP01: *.$domain must point to the Envoy Gateway load balancer, port 80 open from the Internet"
      ;;
    selfsigned)
      ok "self-signed certificates"
      ;;
    *)
      ko "invalid global.tls.issuer"
      fail=1
      ;;
  esac

  # Who can reach HTTPS routes on the Gateway (trusted-ips.yaml)
  local allowed
  allowed=$(allowed_ips)
  if [ -z "$allowed" ]; then
    warn "HTTPS routes are closed (HTTP 403): add your IP to trustedIPs.allowed in $TRUSTED_IPS, then git push"
  elif [[ ",$allowed," == *",0.0.0.0/0,"* ]] || [[ ",$allowed," == *",::/0,"* ]]; then
    warn "HTTPS routes open to the whole Internet ($TRUSTED_IPS: $allowed)"
  else
    ok "HTTPS routes allowed from: $allowed ($TRUSTED_IPS)"
  fi
  if [ "$fail" -eq 0 ]; then
    ok "doctor: OK"
  else
    ko "doctor: some prerequisites are missing"
  fi
  return "$fail"
}

# ---------------------------------------------------------------- install
# Install helm/platform/<name> once with Helm, exactly like ArgoCD will (values.yaml + cluster.yaml + trusted-ips.yaml);
# same release name, so ArgoCD takes it over.
helm_bootstrap() {
  local name=$1 ns=$2 out attempt
  local extra_values=()
  shift 2
  if [ -f "$TRUSTED_IPS" ]; then
    extra_values=(-f "$TRUSTED_IPS")
  fi
  # GitHub-hosted chart downloads sometimes fail (5xx): retry before giving up
  for attempt in 1 2 3 4 5; do
    out=$(helm dependency update "$ROOT/helm/platform/$name" 2>&1) && break
    if [ "$attempt" -eq 5 ]; then
      printf '%s\n' "$out" | tail -20 >&2
      die "downloading the $name chart failed"
    fi
    warn "downloading the $name chart failed, retrying ($attempt/4)"
    sleep $((attempt * 10))
  done
  if ! out=$(helm upgrade --install "$name" "$ROOT/helm/platform/$name" -n "$ns" --create-namespace \
    -f "$CONFIG" ${extra_values[@]+"${extra_values[@]}"} "$@" --wait --timeout 10m 2>&1); then
    clear_busy_line
    printf '%s\n' "$out" | tail -20 >&2
    die "helm install of $name failed (details above)"
  fi
  if [ -n "${KSTACK_VERBOSE:-}" ]; then
    clear_busy_line
    printf '%s\n' "$out"
  fi
}


# ensure_ns NS: create it (if needed) with the kinops label: uninstall deletes it
ensure_ns() {
  kubectl get namespace "$1" >/dev/null 2>&1 || kubectl create namespace "$1" >/dev/null
  kubectl label namespace "$1" kinops.dev/managed=true --overwrite >/dev/null
}

# ---------------------------------------------------------------- namespace ownership
# Every namespace kinops creates has the label kinops.dev/managed=true (ApplicationSets: managedNamespaceMetadata,
# install.sh: ensure_ns). uninstall deletes only those; install stops if a component's namespace exists without it.
NS_LABEL=kinops.dev/managed
# Namespaces of the components: the platform ApplicationSet list + helm/apps/* (kube-system excluded)
kinops_namespaces() {
  local d
  {
    yq -r '.spec.generators[0].list.elements[].namespace' "$APPSET"
    for d in "$ROOT"/helm/apps/*/; do
      if [ -d "$d" ]; then
        basename "$d"
      fi
    done
  } | { grep -vx kube-system || true; } | sort -u
}
# Older kinops installs (no label yet): the namespaces its Applications deploy to. Ours = an ArgoCD running our
# app-of-apps; then argocd + the destination of every Application made by an ApplicationSet.
OLD_NS=""
scan_old_install() {
  OLD_NS=$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.destination.namespace}|{.metadata.ownerReferences[0].kind}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' '$1 == "app-of-apps" {ours = 1} $3 == "ApplicationSet" {ns[$2] = 1}
                 END {if (ours) {print "argocd"; for (n in ns) print n}}') || true
}
# ns_owner NS: none (no such namespace), kinops (label, or deployed by an older kinops) or foreign.
# Call scan_old_install first.
ns_owner() {
  local label
  if ! label=$(kubectl get ns "$1" -o jsonpath='{.metadata.labels.kinops\.dev/managed}' 2>/dev/null); then
    echo none
  elif [ "$label" = true ] || grep -qx -- "$1" <<<"$OLD_NS"; then
    echo kinops
  else
    echo foreign
  fi
}
# Pre-flight (doctor): a component's namespace that already exists and is not kinops' stops the install
namespaces_check() {
  local n apps fail=0
  scan_old_install
  for n in $(kinops_namespaces); do
    [ "$(ns_owner "$n")" = foreign ] || continue
    apps=$(N="$n" yq -r '[.spec.generators[0].list.elements[] | select(.namespace == strenv(N)) | .app] | join(", ")' "$APPSET")
    if [ -n "$apps" ]; then
      apps="component $apps: remove its entry in $APPSET"
    else
      apps="your app: remove $ROOT/helm/apps/$n"
    fi
    ko "namespace $n already exists and was not created by kinops.
     To install, either: $apps, or rename/remove your namespace $n"
    fail=1
  done
  if [ "$fail" -eq 0 ]; then
    ok "component namespaces: free or created by kinops"
  fi
  return "$fail"
}
# Re-run on a cluster installed by an older kinops: its namespaces get the label
label_namespaces() {
  local n
  scan_old_install
  for n in $(kinops_namespaces); do
    if [ "$(ns_owner "$n")" = kinops ] \
       && [ "$(kubectl get ns "$n" -o jsonpath='{.metadata.labels.kinops\.dev/managed}')" != true ]; then
      kubectl label ns "$n" "$NS_LABEL=true" --overwrite >/dev/null
      ok "namespace $n: label $NS_LABEL=true added (installed by an older kinops)"
    fi
  done
  return 0
}

# ensure_secret ns name [type] key=value...  (never overwrites an existing secret)
ensure_secret() {
  local ns=$1 name=$2
  shift 2
  local type=generic
  case "${1:-}" in
    --type=*) type=${1#--type=}; shift ;;
  esac
  ensure_ns "$ns"
  if kubectl -n "$ns" get secret "$name" >/dev/null 2>&1; then
    ok "secret $ns/$name already exists"
    return
  fi
  local args=() kv
  for kv in "$@"; do
    args+=("--from-literal=$kv")
  done
  kubectl -n "$ns" create secret generic "$name" --type="$type" "${args[@]}" >/dev/null
  ok "secret $ns/$name created"
}

# Secrets ArgoCD cannot create: API tokens given in the environment (never stored in Git).
# Your app secrets: Infisical, project 'kubernetes', one folder per app,
# read through the ClusterSecretStores infisical-dev / infisical-staging / infisical-prod.
bootstrap_secrets() {
  local comps=$1 issuer
  issuer=$(cfg .global.tls.issuer)
  if [ "$issuer" = letsencrypt-dns01 ] && [ -n "${DNS01_API_TOKEN:-}" ]; then
    ensure_secret cert-manager "$(cfg .global.tls.dns01.secretName)" "$(cfg .global.tls.dns01.secretKey)=$DNS01_API_TOKEN"
  fi
  if component_enabled external-dns "$comps" && [ -n "${EXTERNAL_DNS_API_TOKEN:-}" ]; then
    ensure_secret external-dns external-dns-api-token "api-token=$EXTERNAL_DNS_API_TOKEN"
  fi
  ok "bootstrap secrets ready"
  return 0
}

# In-cluster resolution of *.<domain> -> Envoy Gateway. Apps call each other over https://<app>.<domain>
# (OIDC with Authentik...). On minikube, k3d or behind NAT the public IP is often not reachable from the pods:
# CoreDNS then answers with the Envoy Gateway proxy service. On by default for sslip.io / nip.io domains,
# KSTACK_INTERNAL_DNS=1|0 to force. Idempotent. CoreDNS belongs to the distribution: bootstrap step, not ArgoCD.
internal_dns() {
  local d want corefile domain_regex rewrite_rule
  d=$(cfg .global.domain)
  want=${KSTACK_INTERNAL_DNS:-}
  if [ -z "$want" ]; then
    case "$d" in
      *.sslip.io|*.nip.io) want=1 ;;
      *) want=0 ;;
    esac
  fi
  [ "$want" = 1 ] || return 0
  if ! corefile=$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null) \
     || [ -z "$corefile" ]; then
    warn "no kube-system/coredns ConfigMap: resolve *.$d to envoy-gateway-proxy.envoy-gateway.svc yourself"
    return 0
  fi
  if grep -q "platform internal-dns" <<<"$corefile"; then
    if grep -q "traefik\.traefik\.svc\.cluster\.local" <<<"$corefile"; then
      corefile=${corefile//traefik.traefik.svc.cluster.local/envoy-gateway-proxy.envoy-gateway.svc.cluster.local}
      kubectl -n kube-system create configmap coredns --from-literal=Corefile="$corefile" --dry-run=client -o yaml \
        | kubectl -n kube-system apply -f - >/dev/null 2>&1
      kubectl -n kube-system rollout restart deployment coredns >/dev/null 2>&1 || true
      ok "CoreDNS: *.$d -> Envoy Gateway (migrated from Traefik)"
      return 0
    fi
    ok "CoreDNS: *.$d -> Envoy Gateway (already set)"
    return 0
  fi
  # Add a rewrite rule just before the `kubernetes` plugin block of the Corefile
  domain_regex=${d//./\\.}
  rewrite_rule="    rewrite name regex (.*)\\.$domain_regex envoy-gateway-proxy.envoy-gateway.svc.cluster.local answer auto # platform internal-dns"
  corefile=$(awk -v r="$rewrite_rule" '!done && /^[[:space:]]*kubernetes[[:space:]]/ {print r; done=1} {print}' <<<"$corefile")
  if ! grep -q "platform internal-dns" <<<"$corefile"; then
    warn "CoreDNS: no kubernetes block, rewrite not added"
    return 0
  fi
  kubectl -n kube-system create configmap coredns --from-literal=Corefile="$corefile" --dry-run=client -o yaml \
    | kubectl -n kube-system apply -f - >/dev/null 2>&1
  kubectl -n kube-system rollout restart deployment coredns >/dev/null 2>&1 || true
  ok "CoreDNS: *.$d -> Envoy Gateway inside the cluster (KSTACK_INTERNAL_DNS=0 to skip)"
}

install() {
  local comps app_count
  comps=$(enabled_components)
  app_count=$(( $(printf '%s\n' "$comps" | grep -c .) + 1 ))   # + app-of-apps
  doctor || die "checks failed: fix the problems above (details: ./install.sh doctor)"
  section "Bootstrap"
  info "Pack $PACK -> ArgoCD will deploy: $(tr '\n' ' ' <<<"$comps")"
  label_namespaces
  bootstrap_secrets "$comps"
  internal_dns

  if component_enabled cilium "$comps"; then
    busy Cilium "installing (CNI, before everything else)..."
    # LB pool / L2 policy CRDs only exist once the Cilium operator runs: ArgoCD adds them right after.
    helm_bootstrap cilium kube-system --set ciliumLB.enabled=false
    kubectl wait --for=condition=Ready nodes --all --timeout=5m >/dev/null \
      || die "nodes not Ready after Cilium: kubectl get nodes"
    step Cilium "installed, nodes Ready"
  fi

  busy ArgoCD "installing, takes ~2 min..."
  # The HTTPRoute needs the Gateway API CRDs, installed later by the envoy-gateway component:
  # ArgoCD creates it when it takes itself over
  ensure_ns argocd
  helm_bootstrap argocd argocd --set argo-cd.server.httproute.enabled=false
  step ArgoCD installed
  info "UI now (no ingress needed): kubectl -n argocd port-forward svc/argocd-server 8080:443  ->  https://localhost:8080"

  if [ -n "${GIT_TOKEN:-}" ]; then
    kubectl -n argocd apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: gitops-repo
  namespace: argocd
  labels: {argocd.argoproj.io/secret-type: repo-creds}
stringData:
  type: git
  url: $(r=$(repo); echo "${r%/*}")
  username: ${GIT_USERNAME:-git}
  password: ${GIT_TOKEN}
YAML
    ok "Git credential registered in ArgoCD (fork + your other repos of the same owner)"
  fi

  local resync=""
  if kubectl -n argocd get applications -o name 2>/dev/null | grep -q .; then
    resync=1   # re-run: wait_apps syncs what the new settings changed
  fi
  kubectl apply -f "$APP" >/dev/null
  local r
  r=$(repo)
  r=${r#*://}
  r=${r%.git}
  step GitOps "syncing from ${r} ($(rev))"
  access_hint

  section "Deploying applications ($app_count apps)"
  [ -n "$TTY" ] || info "Ctrl+C is safe: ArgoCD keeps syncing"
  trap 'clear_busy_line; printf "\n\n Stopped waiting: ArgoCD keeps deploying (kubectl -n argocd get applications)\n"; summary; exit 0' INT
  local rc=0
  wait_apps "$comps" "$resync" "" || rc=1
  trap - INT
  summary
  return $rc
}

# Re-run: new settings change the Applications' spec, but the platform ApplicationSet (RollingSync) turns
# auto-sync off and skips an Application that still reports Synced. So we sync, once per spec version,
# every Application whose spec differs from its last sync. Succeeds when no sync is left to start or wait for.
SYNCED=""
resync_changed() {
  local app pending=0
  # yq has no if/then/else (jq only) and older v4 has no tostring: print "name generation busy" and join in bash
  local name gen busy
  for app in $(kubectl -n argocd get applications -o json 2>/dev/null | yq -p json -r '.items[]
      | select(.status.operationState.syncResult.source != null)
      | select(.operation != null
               or (.spec.source | to_json(0)) != (.status.operationState.syncResult.source | to_json(0)))
      | [.metadata.name, .metadata.generation, (.operation != null or .status.operationState.phase == "Running")]
      | @tsv' | while read -r name gen busy; do
        if [ "$busy" = true ]; then echo "$name@$gen=busy"; else echo "$name@$gen"; fi
      done); do
    if [[ "$app" == *=busy ]]; then
      pending=$((pending + 1))
    elif [[ " $SYNCED " != *" $app "* ]]; then
      kubectl -n argocd patch application "${app%@*}" --type merge \
        -p '{"operation":{"initiatedBy":{"username":"kinops-install"},"sync":{"prune":true}}}' >/dev/null 2>&1 || true
      SYNCED+=" $app"
      pending=$((pending + 1))
    fi
  done
  [ "$pending" -eq 0 ]
}

wait_apps() {
  # ArgoCD deploys every app in parallel; this shows each app's status until all are ready (no time limit by
  # default, ARGOCD_TIMEOUT=<seconds> to cap it). Ctrl+C is safe: ArgoCD keeps deploying.
  # Terminal: one line per app, redrawn in place when a status changes. CI/pipe: one line per change.
  local comps=$1 resync=${2:-} header=${3:-} timeout=${ARGOCD_TIMEOUT%s} app_names app app_count=0 name_width=8 start=$SECONDS
  local header_lines=0
  [ -n "$header" ] && header_lines=1
  app_names="app-of-apps $comps"
  local hidden=""
  if [ "${4:-}" = only ]; then   # first-app: one line, its app; the others (envoy-gateway) are waited for, not shown
    app_names=$comps
    hidden=" ${comps% *} "
    if [ "$hidden" = " $comps " ]; then
      hidden=""
    fi
  fi
  for app in $app_names; do
    if [[ "$hidden" == *" $app "* ]]; then
      continue
    fi
    app_count=$((app_count + 1))
    if [ "${#app}" -gt "$name_width" ]; then
      name_width=${#app}
    fi
  done
  local rc=0 prev_screen="" drawn_lines=0 elapsed=0 index argocd_status status screen line icon not_ready
  local -a last_status=()
  local clean=0 tick=0 poll
  # Envoy Gateway "progressing" for KSTACK_LB_HINT_AFTER s (default 20): check its service every 10 s, explain a missing IP
  local lb_hint_after=${KSTACK_LB_HINT_AFTER:-20} lb_next="" lb_hint="" tunnel="?" cols max_w
  lb_hint_after=${lb_hint_after%s}
  if ! [ "$lb_hint_after" -ge 0 ] 2>/dev/null; then
    lb_hint_after=20
  fi
  cols=$(tput cols 2>/dev/null) || true
  if ! [ "${cols:-0}" -gt 0 ] 2>/dev/null; then
    cols=80
  fi
  while :; do
    # Terminal: redraw every second (timer), ask ArgoCD every 2 s. CI/pipe: every 2 s.
    poll=$(( tick % 2 == 0 || ${#TTY} == 0 ))
    tick=$((tick + 1))
    if [ "$poll" -eq 1 ]; then
      # Re-run: done after 5 polls in a row with nothing to sync (app-of-apps updates the ApplicationSets,
      # which then update their Applications)
      if [ -n "$resync" ]; then
        if resync_changed; then
          clean=$((clean + 1))
        else
          clean=0
        fi
      fi
      # One line per Application, "<name>=<sync>/<health>" (e.g. "envoy-gateway=Synced/Healthy").
      # A leading newline lets us find "\n<name>=" for each app below, without a grep per app.
      argocd_status=$'\n'$(kubectl -n argocd get applications \
        -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.status}/{.status.health.status}{"\n"}{end}' \
        2>/dev/null || true)
    fi
    elapsed=$(( SECONDS - start ))
    screen=""
    if [ -n "$TTY" ]; then
      printf -v screen '%s%s%s\033[K\n' "$COLOR_DIM" "$(duration "$elapsed")" "$COLOR_RESET"
      if [ -n "$header" ]; then
        screen="$header"$'\033[K\n'"$screen"
      fi
    fi
    not_ready=0
    index=0
    local hidden_pending=0
    for app in $app_names; do
      index=$((index + 1))
      status=""
      if [[ "$argocd_status" == *$'\n'"$app="* ]]; then
        status=${argocd_status#*$'\n'"$app="}   # drop everything up to "<app>="
        status=${status%%$'\n'*}                # keep the rest of that line: "<sync>/<health>"
      fi
      case "$status" in
        Synced/Healthy) icon="${COLOR_OK}OK${COLOR_RESET}  " status=ready ;;
        */Degraded)     icon="${COLOR_WARN}WARN${COLOR_RESET}" status=degraded; not_ready=$((not_ready + 1)) ;;
        ""|/|*/)        icon="${COLOR_DIM}...${COLOR_RESET} " status=pending; not_ready=$((not_ready + 1)) ;;
        */Healthy)      icon="${COLOR_DIM}...${COLOR_RESET} " status=syncing; not_ready=$((not_ready + 1)) ;;
        */Missing)      icon="${COLOR_DIM}...${COLOR_RESET} " status=deploying; not_ready=$((not_ready + 1)) ;;
        *)              icon="${COLOR_DIM}...${COLOR_RESET} " status=$(tr '[:upper:]' '[:lower:]' <<<"${status#*/}")
                        not_ready=$((not_ready + 1)) ;;
      esac
      if [ -n "$hidden" ]; then   # first-app: its app starts while Envoy Gateway adds its HTTPS listener
        if [[ "$hidden" == *" $app "* ]]; then
          if [ "$status" != ready ]; then
            hidden_pending=1
          fi
          continue
        fi
        if [ "$status" = degraded ] || { [ "$status" = ready ] && [ "$hidden_pending" -eq 1 ]; }; then
          icon="${COLOR_DIM}...${COLOR_RESET} " status=starting
        fi
      fi
      if [ "$app" = envoy-gateway ]; then
        if [ "$status" != progressing ]; then
          lb_next="" lb_hint=""
        elif [ -z "$lb_next" ]; then
          lb_next=$(( SECONDS + lb_hint_after ))
        elif [ "$SECONDS" -ge "$lb_next" ]; then
          lb_next=$(( SECONDS + 10 )) lb_hint=""
          if gateway_lb_pending; then
            if [ "$tunnel" = "?" ]; then
              tunnel=$(local_tunnel_cmd) || tunnel=""
            fi
            lb_hint="waiting for LB IP (no LoadBalancer controller?)"
            if [ -n "$tunnel" ]; then
              lb_hint="waiting for LB IP - run: $tunnel"
            fi
          fi
        fi
        if [ -n "$lb_hint" ]; then
          icon="${COLOR_WARN}WARN${COLOR_RESET}" status=$lb_hint
        fi
      fi
      if [ -n "$TTY" ]; then
        # one screen line per app (a wrapped line would break the redraw): cut the status to the width
        max_w=$(( cols - name_width - 7 > 10 ? cols - name_width - 7 : 10 ))
        if [ "${#status}" -gt "$max_w" ]; then
          status="${status:0:$(( max_w - 3 ))}..."
        fi
        printf -v line '   %s %-*s %s\033[K\n' "$icon" "$name_width" "$app" "$status"
        screen+=$line
      elif [ "${last_status[index]:-}" != "$status" ]; then
        printf '   %s %-*s %s\n' "$icon" "$name_width" "$app" "$status"
        last_status[index]=$status
      fi
    done
    # Terminal: move the cursor back up and redraw all the lines, only when something changed
    if [ -n "$TTY" ] && [ "$screen" != "$prev_screen" ]; then
      if [ "$drawn_lines" -gt 0 ]; then
        printf '\033[%dA' "$drawn_lines"
      fi
      printf '%s' "$screen"
      prev_screen=$screen
      drawn_lines=$(( app_count + 1 + header_lines ))
    fi
    if [ "$not_ready" -eq 0 ] && { [ -z "$resync" ] || [ "$clean" -ge 5 ]; }; then
      break
    fi
    if [ "${timeout:-0}" -gt 0 ] && [ "$elapsed" -ge "$timeout" ]; then
      rc=1
      break
    fi
    if [ -n "$TTY" ]; then
      sleep 1
    else
      sleep 2
    fi
  done
  if [ "$rc" -eq 0 ]; then
    ok "All apps ready ($(duration "$elapsed"))"
    return 0
  fi
  warn "still not ready after ${timeout}s (ArgoCD keeps deploying: kubectl -n argocd get applications)"
  if gateway_lb_pending; then
    if [ "$tunnel" = "?" ]; then
      tunnel=$(local_tunnel_cmd) || tunnel=""
    fi
    if [ -n "$tunnel" ]; then
      warn "Envoy Gateway has no load balancer IP: run '$tunnel' in another terminal"
    else
      warn "Envoy Gateway has no load balancer IP: kind -> cloud-provider-kind; minikube -> 'minikube tunnel'; homelab -> Cilium L2 (ciliumLB) or NodePort"
    fi
  fi
  return 1
}

# access_box "<comps>" <domain>: URL + login of every enabled component with a UI whose secret exists.
# Passwords are never printed: only the command that reads them. Plain text (saved to kstack-access.txt).
secret_exists() { kubectl -n "$1" get secret "$2" >/dev/null 2>&1; }
# secret_cmd NS NAME KEY: the command that prints that secret value
secret_cmd() { printf "kubectl -n %s get secret %s -o jsonpath='{.data.%s}' | base64 -d" "$1" "$2" "$3"; }
access_box() {
  local comps=$1 d=$2 count=0
  # print_login TITLE HOST USER PASSWORD_CMD
  print_login() {
    [ "$count" -gt 0 ] && printf '\n'
    printf '  %-10s %s\n' "$1" "https://$2.$d"
    printf '  %-10s %-9s %s\n' "" "user" "$3" "" "password" "$4"
    count=$((count + 1))
  }
  # print_forward TITLE URL COMMAND NOTE (not on the Gateway: kubectl port-forward only)
  print_forward() {
    [ "$count" -gt 0 ] && printf '\n'
    printf '  %-10s %s\n' "$1" "$2"
    printf '  %-10s %-9s %s\n' "" "run" "$3" "" "note" "$4"
    count=$((count + 1))
  }
  # Only show logins that already work (their secret exists)
  if secret_exists argocd argocd-initial-admin-secret; then
    print_login ArgoCD argocd admin "$(secret_cmd argocd argocd-initial-admin-secret password)"
  fi
  if component_enabled infisical "$comps" && secret_exists infisical infisical-admin; then
    print_login Infisical infisical "$(secret_cmd infisical infisical-admin email)" \
      "$(secret_cmd infisical infisical-admin password)"
  fi
  if component_enabled monitoring "$comps" && secret_exists monitoring grafana-admin; then
    print_login Grafana grafana admin "$(secret_cmd monitoring grafana-admin admin-password)"
  fi
  if component_enabled radar "$comps"; then
    print_forward Radar http://localhost:8083 "kubectl -n radar port-forward svc/radar 8083:9280" \
      "port-forward only (no OIDC)"
  fi
  if [ "$count" -eq 0 ]; then
    printf '  %s\n' "No login ready yet: kubectl -n argocd get applications"
  fi
  return 0
}

# ./install.sh password <argocd|infisical|grafana>
password() {
  local ns name key value user=""
  case "${1:-}" in
    argocd) ns=argocd name=argocd-initial-admin-secret key=password ;;
    infisical) ns=infisical name=infisical-admin key=password ;;
    grafana) ns=monitoring name=grafana-admin key=admin-password ;;
    *) die "usage: $(self_cmd) password <argocd|infisical|grafana>" ;;
  esac
  value=$(kubectl -n "$ns" get secret "$name" -o jsonpath="{.data.${key}}" 2>/dev/null | base64 -d 2>/dev/null) \
    || value=""
  [ -n "$value" ] || die "$1 is not ready yet (no secret $ns/$name): wait for ArgoCD (kubectl -n argocd get applications)"
  if [ "$1" = infisical ]; then
    user=$(kubectl -n "$ns" get secret "$name" -o jsonpath='{.data.email}' 2>/dev/null | base64 -d 2>/dev/null) \
      || user=""
    printf 'user:     %s\npassword: %s\n' "$user" "$value"
  else
    printf '%s\n' "$value"
  fi
}

# Local clusters (kind, minikube): print the tunnel that gives Envoy Gateway its IP (other clusters: return 1)
local_tunnel_cmd() {
  local node_info sudo=""
  node_info=$(kubectl get nodes -o jsonpath='{.items[0].metadata.labels}{.items[0].spec.providerID}' 2>/dev/null) || true
  if [ "$(uname -s)" = Darwin ] || [ -n "${WINDIR:-}" ]; then
    sudo=1   # macOS / Windows: cloud-provider-kind runs with sudo there
  fi
  case "$node_info" in
    *kind://*) echo "${sudo:+sudo }cloud-provider-kind --gateway-channel disabled" ;;
    *minikube.k8s.io*) echo "minikube tunnel" ;;
    *) return 1 ;;
  esac
}

# Envoy Gateway proxy LoadBalancer service has no IP yet
gateway_lb_pending() {
  [ "$(kubectl -n envoy-gateway get svc envoy-gateway-proxy -o jsonpath='{.spec.type}/{.status.loadBalancer.ingress}' 2>/dev/null)" \
    = LoadBalancer/ ]
}

# Local clusters (kind, minikube): the tunnel to run, before the apps deploy
access_hint() {
  local tunnel
  tunnel=$(local_tunnel_cmd) || return 0
  clear_busy_line
  section "Before you start"
  info "In another terminal, keep this running (gives Envoy Gateway its IP):"
  printf '    %s%s%s\n' "$COLOR_BOLD" "$tunnel" "$COLOR_RESET"
  # The browser then reaches Envoy Gateway from the node's Docker network, not from your public IP
  local node_ip docker_net
  node_ip=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null) || true
  docker_net="${node_ip%.*}.0/24"
  if [[ ",$(allowed_ips)," == *",$docker_net,"* ]]; then
    return 0
  fi
  if [ -n "${KSTACK_DEMO:-}" ]; then   # the demo allows it, unless KSTACK_ALLOWED_IPS replaced the list
    warn "HTTPS routes answer 403 to that tunnel: run the demo again with KSTACK_ALLOWED_IPS=$docker_net"
  else
    warn "HTTPS routes answer 403 to that tunnel: add $docker_net to trustedIPs.allowed ($TRUSTED_IPS)"
  fi
}

# ---------------------------------------------------------------- /etc/hosts management
# Portable DNS resolution. If KSTACK_HOSTS_FILE is a non-default override, check that file first (QA determinism).
resolve_host_ip() {
  local host=$1 hf="${KSTACK_HOSTS_FILE:-/etc/hosts}" ip=""
  if [ -n "${KSTACK_HOSTS_FILE:-}" ] && [ "$hf" != "/etc/hosts" ] && [ -r "$hf" ]; then
    ip=$(awk -v h="$host" '
      /^[[:space:]]*#/ {next}
      {
        for (i=2; i<=NF; i++) {
          if ($i ~ /^#/) break
          if ($i == h) { print $1; exit }
        }
      }' "$hf" 2>/dev/null || true)
    if [ -n "$ip" ]; then
      printf '%s' "$ip"
      return 0
    fi
  fi
  if type -P getent >/dev/null 2>&1; then
    ip=$(getent hosts "$host" 2>/dev/null | awk '{print $1; exit}')
  elif type -P dscacheutil >/dev/null 2>&1; then
    ip=$(dscacheutil -q host -a name "$host" 2>/dev/null | awk '/^ip_address: /{print $2; exit}')
  elif type -P dig >/dev/null 2>&1; then
    ip=$(dig +short "$host" 2>/dev/null | awk '/^[0-9a-fA-F.:]+$/{print $1; exit}')
  fi
  printf '%s' "$ip"
}

hosts_validate_ip() {
  local ip=$1 o1 o2 o3 o4
  local re_ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
  local re_ipv6='^[0-9A-Fa-f:]+$'
  if [[ "$ip" =~ $re_ipv4 ]]; then
    IFS=. read -r o1 o2 o3 o4 <<<"$ip"
    [ "$o1" -le 255 ] && [ "$o2" -le 255 ] && [ "$o3" -le 255 ] && [ "$o4" -le 255 ]
    return $?
  fi
  [[ "$ip" =~ $re_ipv6 ]] && [[ "$ip" == *:* ]]
}

hosts_validate_host() {
  local h=$1 re='^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'
  [ -n "$h" ] && [[ "$h" =~ $re ]] && [[ "$h" != *..* ]]
}

hosts_safe_id() {
  local v
  v=$(printf '%s' "$1" | tr -cd 'A-Za-z0-9._:-')
  [ -n "$v" ] || v=default
  printf '%s' "$v"
}

# write_hosts_tmp FILE TMP: write TMP to FILE (directly, or through sudo). Returns non-zero if it cannot.
write_hosts_tmp() {
  local file=$1 tmp=$2
  if [ -w "$file" ] || { [ ! -e "$file" ] && [ -w "$(dirname "$file")" ]; }; then
    cat "$tmp" >"$file" || return $?
    return 0
  fi
  if type -P sudo >/dev/null 2>&1; then
    if [ -n "${KSTACK_YES:-}" ] || ! can_prompt; then
      # shellcheck disable=SC2024 # redirect reads tmp as current user; sudo writes
      sudo -n tee "$file" >/dev/null <"$tmp" || return $?
      return 0
    fi
    # shellcheck disable=SC2024 # redirect reads tmp as current user; sudo writes
    sudo -v </dev/tty && sudo -n tee "$file" >/dev/null <"$tmp" || return $?
    return 0
  fi
  return 1
}

# write_hosts_file FILE TAG LINE: replace exact TAG line or append LINE. Preserves permissions/ownership.
write_hosts_file() {
  local file=$1 tag=$2 line=$3 tmp rc=0
  tmp=$(mktemp "${TMPDIR:-/tmp}/kinops-hosts.XXXXXX") || return 1
  if [ -f "$file" ]; then
    [ -r "$file" ] || { rm -f "$tmp"; return 1; }
    awk -v tag="$tag" '
      {
        end=$0
        sub(/[[:space:]]+$/, "", end)
        n=length(end)
        if (n >= length(tag) && substr(end, n - length(tag) + 1) == tag) next
        print
      }' "$file" >"$tmp" || { rm -f "$tmp"; return 1; }
  fi
  printf '%s\n' "$line" >>"$tmp"
  write_hosts_tmp "$file" "$tmp" || rc=1
  rm -f "$tmp"
  return "$rc"
}

# sync_etc_hosts HOSTS_SPACE_SEPARATED IP TAG LABEL
sync_etc_hosts() {
  local hosts=$1 ip=$2 tag=$3 label=${4:-entries}
  local hosts_file="${KSTACK_HOSTS_FILE:-/etc/hosts}"
  local host line answer all_hosts="" needs_update=0
  case "$hosts" in
    *$'\n'*|*$'\r'*) warn "skipping /etc/hosts update: hostname contains a newline"; return 0 ;;
  esac
  case "$tag" in
    *$'\n'*|*$'\r'*) warn "skipping /etc/hosts update: invalid tag"; return 0 ;;
  esac
  if ! hosts_validate_ip "$ip"; then
    warn "skipping /etc/hosts update: invalid IP '$ip'"
    return 0
  fi
  for host in $hosts; do
    if ! hosts_validate_host "$host"; then
      warn "skipping /etc/hosts update: invalid hostname '$host'"
      return 0
    fi
    all_hosts+=" $host"
    if [ "$(resolve_host_ip "$host")" != "$ip" ]; then
      needs_update=1
    fi
  done
  [ "$needs_update" -eq 1 ] || return 0
  line="$ip$all_hosts $tag"

  section "Local DNS (/etc/hosts)"
  info "Proposed $label:"
  printf '    %s\n' "$line"

  if [ "${KSTACK_NO_HOSTS:-}" = 1 ]; then
    warn "KSTACK_NO_HOSTS=1: not updating $hosts_file"
    info "Manual: echo '$line' | sudo tee -a $hosts_file"
    return 0
  fi

  if [ -z "${KSTACK_YES:-}" ] && can_prompt; then
    read -r -p "  ${COLOR_PROMPT}Add these entries to $hosts_file? (sudo password may be requested)${COLOR_STDERR_RESET} [Y/n]: " answer </dev/tty || true
    case "${answer:-y}" in
      n|N|no|NO) warn "Skipped /etc/hosts update"; info "Manual: echo '$line' | sudo tee -a $hosts_file"; return 0 ;;
    esac
  else
    # non-interactive: only write if directly writable or passwordless sudo
    if [ -w "$hosts_file" ] || { [ ! -e "$hosts_file" ] && [ -w "$(dirname "$hosts_file")" ]; }; then
      :
    elif type -P sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
      :
    else
      warn "Cannot update $hosts_file non-interactively (no write access / no passwordless sudo)"
      info "Manual: echo '$line' | sudo tee -a $hosts_file"
      return 0
    fi
  fi

  if write_hosts_file "$hosts_file" "$tag" "$line"; then
    ok "Updated $hosts_file ($label)"
  else
    warn "Could not update $hosts_file"
    info "Manual: echo '$line' | sudo tee -a $hosts_file"
  fi
  return 0
}

# remove_etc_hosts: remove kinops-managed lines for the current context (platform + app tags).
remove_etc_hosts() {
  local hosts_file="${KSTACK_HOSTS_FILE:-/etc/hosts}"
  local ctx tag prefix tmp answer
  [ -f "$hosts_file" ] || return 0
  ctx=$(hosts_safe_id "$(active_context)")
  tag="# kinops:${ctx}"
  prefix="# kinops:${ctx}:app:"

  tmp=$(mktemp "${TMPDIR:-/tmp}/kinops-hosts.XXXXXX") || return 0
  awk -v tag="$tag" -v prefix="$prefix" '
    {
      end=$0
      sub(/[[:space:]]+$/, "", end)
      n=length(end)
      if (n >= length(tag) && substr(end, n - length(tag) + 1) == tag) next
      line=$0
      rest=line
      drop=0
      while ((p = index(rest, prefix)) > 0) {
        before = length(line) - length(rest) + p - 1
        if (before == 0 || substr(line, before, 1) ~ /[[:space:]]/) { drop=1; break }
        rest = substr(rest, p + 1)
      }
      if (!drop) print
    }' "$hosts_file" >"$tmp" || { rm -f "$tmp"; return 0; }

  if cmp -s "$hosts_file" "$tmp"; then
    rm -f "$tmp"
    return 0
  fi

  if [ -w "$hosts_file" ] || { [ ! -e "$hosts_file" ] && [ -w "$(dirname "$hosts_file")" ]; }; then
    :
  elif type -P sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    :
  elif [ -z "${KSTACK_YES:-}" ] && can_prompt && type -P sudo >/dev/null 2>&1; then
    read -r -p "  ${COLOR_PROMPT}Remove kinops entries from $hosts_file? (sudo password may be requested)${COLOR_STDERR_RESET} [Y/n]: " answer </dev/tty || true
    case "${answer:-y}" in
      n|N|no|NO) warn "Skipped /etc/hosts cleanup"; info "Manual: remove lines containing '$tag' from $hosts_file"; rm -f "$tmp"; return 0 ;;
    esac
  else
    warn "Cannot clean $hosts_file non-interactively (no write access / no passwordless sudo)"
    info "Manual: remove lines containing '$tag' from $hosts_file"
    rm -f "$tmp"
    return 0
  fi

  if write_hosts_tmp "$hosts_file" "$tmp"; then
    ok "Removed kinops entries from $hosts_file"
  else
    warn "Could not clean $hosts_file"
    info "Manual: remove lines containing '$tag' from $hosts_file"
  fi
  rm -f "$tmp"
  return 0
}

# At the end: the /etc/hosts line with the real Envoy Gateway IP, if the URLs do not resolve to it
hosts_hint() {
  local d ip entry hosts="" ctx tag
  d=$(cfg .global.domain)
  case "$d" in
    *.sslip.io|*.nip.io) ;;
    *) return 0 ;;
  esac
  ip=$(kubectl -n envoy-gateway get svc envoy-gateway-proxy -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null) || true
  [ -n "$ip" ] || return 0
  # entry = <component>:<hostname>; argocd is always deployed
  for entry in argocd infisical:infisical monitoring:grafana; do
    if [ "$entry" != argocd ] && ! component_enabled "${entry%%:*}" "$(enabled_components)"; then
      continue
    fi
    hosts+=" ${entry#*:}.$d"
  done
  ctx=$(hosts_safe_id "$(active_context)")
  tag="# kinops:${ctx}"
  sync_etc_hosts "${hosts# }" "$ip" "$tag" "platform hosts"
}

# app_hosts_hint HOST [APP_NAME]: /etc/hosts line for the first app
app_hosts_hint() {
  local host=$1 app_name=${2:-$1} ip ctx tag
  ip=$(kubectl -n envoy-gateway get svc envoy-gateway-proxy -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null) || true
  [ -n "$ip" ] || return 0
  ctx=$(hosts_safe_id "$(active_context)")
  tag="# kinops:${ctx}:app:$(hosts_safe_id "$app_name")"
  sync_etc_hosts "$host" "$ip" "$tag" "app host"
}

summary() {
  hosts_hint
  local d out
  d=$(cfg .global.domain)
  section "Access"
  out=$(access_box "$(enabled_components)" "$d")
  printf '%s\n' "$out" >"$ROOT/kstack-access.txt"
  if [ -n "$COLOR_BOLD" ]; then
    printf '%s\n' "$out" | sed -E "s/^  ([A-Za-z]+)/  ${COLOR_BOLD}\1${COLOR_RESET}/"
  else
    printf '%s\n' "$out"
  fi
  printf '\n  %sSaved to %s (no passwords)%s\n' "$COLOR_DIM" "$ROOT/kstack-access.txt" "$COLOR_RESET"
  section "Trusted IPs"
  if [ -z "$(allowed_ips)" ]; then
    warn "HTTPS routes are closed (403 for everyone)"
    printf '\n  Access now:\n'
    printf '  %s%-10s %-24s %s%s\n' "$COLOR_BOLD" "UI" "URL" "COMMAND" "$COLOR_RESET"
    printf '  %-10s %-24s %s\n' \
      ArgoCD https://localhost:8080 "kubectl -n argocd port-forward svc/argocd-server 8080:443" \
      Grafana http://localhost:8081 "kubectl -n monitoring port-forward svc/monitoring-grafana 8081:80" \
      Infisical http://localhost:8082 "kubectl -n infisical port-forward svc/infisical-infisical-standalone-infisical 8082:8080"
    printf '\n  Open them to your IP in %s, then git push:\n' "$TRUSTED_IPS"
    printf '    trustedIPs:\n      allowed:\n        - <your-ip>/32\n'
    printf '\n  Behind Cloudflare or a load balancer: README > Trusted IPs\n\n'
  else
    info "HTTPS routes only answer: $(allowed_ips) ($TRUSTED_IPS)"
  fi
  if [ -z "${KSTACK_DEMO:-}" ]; then
    info "To change anything: edit $CONFIG, $TRUSTED_IPS or $ROOT/helm/, then git push"
  fi
  return 0
}

# ---------------------------------------------------------------- configure (first run)
# When cluster.yaml still has example.com (or ArgoCD does not follow this clone yet), or with `configure`:
# ask a few questions, write cluster.yaml + trusted-ips.yaml + argocd/, show the diff, commit and push. Never in demo mode (try.sh).

# can_prompt: is there a terminal to ask questions on (also true under curl | bash)?
can_prompt() { { : </dev/tty; } 2>/dev/null; }
# ask CURRENT "Question" DEFAULT: prints the answer on stdout, the question goes to the terminal (stderr).
# No question if CURRENT is set, with KSTACK_YES=1 or without a terminal: prints CURRENT, else DEFAULT.
#   KSTACK_IP=$(ask "$KSTACK_IP" "IP of the cluster" "$ip")
ask() {
  local current=$1 question=$2 default=$3 answer=""
  if [ -n "$current" ] || [ -n "${KSTACK_YES:-}" ] || ! can_prompt; then
    printf '%s' "${current:-$default}"
    return 0
  fi
  read -r -p "  ${COLOR_PROMPT}${question}${COLOR_STDERR_RESET} [${default:-none}]: " answer </dev/tty || true
  printf '%s' "${answer:-$default}"
}
setup() {
  local force=${1:-} origin branch
  [ -z "${KSTACK_DEMO:-}" ] || return 0
  origin=${KSTACK_REPO:-$(git -C "$ROOT" remote get-url origin 2>/dev/null)} \
    || die "run install.sh from a git clone of your fork"
  origin=$(sed -E "s#://[^@/]+@#://#" <<<"${origin%.git}.git")   # never write credentials into Git
  case "$origin" in
    git@github.com:*) origin="https://github.com/${origin#git@github.com:}" ;;
  esac
  branch=${KSTACK_BRANCH:-$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)}
  # Already configured for this clone: install as is
  if [ -z "$force" ] && [ "$(repo)" = "$origin" ] && [ "$(rev)" = "$branch" ] \
     && [ -n "$(cfg .global.domain)" ] && [ "$(cfg .global.domain)" != example.com ]; then
    info "configured (cluster.yaml: $(cfg .global.domain))"
    info "installing as is (./install.sh configure to change)"
    return 0
  fi
  if is_public_repo "$origin"; then
    die "that is our public repo: use your fork (or scripts/try.sh for a demo)"
  fi
  kubectl version --request-timeout=10s >/dev/null 2>&1 || die "no reachable cluster in kubectl context $(active_context).
  No Kubernetes? k3s in one minute: curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC=\"--disable traefik\" sh -"
  info "context: $(active_context). Configuring $origin ($branch). A few questions (Enter = default):"
  local ip
  ip=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
  KSTACK_EMAIL=${KSTACK_EMAIL:-}
  KSTACK_DOMAIN=$(ask "${KSTACK_DOMAIN:-}" "Domain (empty = <ip>.sslip.io with self-signed certs)" "")
  if [ -n "$KSTACK_DOMAIN" ]; then
    KSTACK_EMAIL=$(ask "$KSTACK_EMAIL" "Email for Let's Encrypt (empty = self-signed)" "")
  fi
  KSTACK_IP=$(ask "${KSTACK_IP:-}" "IP your browser uses to reach the cluster (Envoy Gateway node / LB)" "$ip")
  KSTACK_CILIUM=$(ask "${KSTACK_CILIUM:-}" "Install Cilium (only for a cluster created WITHOUT a CNI) true/false" false)
  # Trusted IPs for HTTPS routes: KSTACK_ALLOWED_IPS, else current list, else auto-detected (public /32 + local RFC1918 /24).
  # Type "none" (or KSTACK_ALLOWED_IPS=none) for fail-closed [].
  local default_ips raw_ips validated_ips bad_ip
  if [ -n "${KSTACK_ALLOWED_IPS:-}" ]; then
    if ! validated_ips=$(validate_trusted_ips_list "$KSTACK_ALLOWED_IPS" 2>&1); then
      die "invalid IP or CIDR in KSTACK_ALLOWED_IPS: $validated_ips (expected e.g. 203.0.113.7/32, 192.168.1.0/24, or 'none')"
    fi
    KSTACK_ALLOWED_IPS=$validated_ips
  else
    default_ips=$(allowed_ips)
    if [ -z "$default_ips" ]; then
      default_ips=$(detect_trusted_ips "$KSTACK_IP")
    fi
    if [ -n "${KSTACK_YES:-}" ] || ! can_prompt; then
      if ! validated_ips=$(validate_trusted_ips_list "$default_ips" 2>&1); then
        die "invalid default IP or CIDR: $validated_ips"
      fi
      KSTACK_ALLOWED_IPS=$validated_ips
    else
      while :; do
        raw_ips=""
        read -r -p "  ${COLOR_PROMPT}Trusted IPs for HTTPS routes (comma-separated, 'none' to close all)${COLOR_STDERR_RESET} [${default_ips:-none}]: " raw_ips </dev/tty || true
        if [ -z "$raw_ips" ]; then
          raw_ips=$default_ips
        fi
        if validated_ips=$(validate_trusted_ips_list "$raw_ips" 2>&1); then
          KSTACK_ALLOWED_IPS=$validated_ips
          break
        fi
        bad_ip=$validated_ips
        warn "invalid IP or CIDR: $bad_ip (expected e.g. 203.0.113.7/32, 192.168.1.0/24, 2001:db8::/64, or 'none')"
      done
    fi
  fi
  local dom=${KSTACK_DOMAIN:-${KSTACK_IP}.sslip.io} tls=selfsigned issuer=selfsigned-ca
  if [ -n "$KSTACK_EMAIL" ]; then
    tls=letsencrypt-http01
    issuer=letsencrypt
  fi

  # 1. cluster.yaml and trusted-ips.yaml: your settings
  D="$dom" T="$tls" I="$issuer" E="${KSTACK_EMAIL:-admin@$dom}" yq -i '
    .global.domain = strenv(D) | .global.tls.issuer = strenv(T) | .global.issuer = strenv(I) |
    .global.tls.email = strenv(E) | del(.global.platformAccess)' "$CONFIG"
  if [ ! -f "$TRUSTED_IPS" ]; then
    cat >"$TRUSTED_IPS" <<'EOF'
# trusted-ips.yaml: IPs and CIDRs allowed to reach HTTPS routes on the Gateway.
# Edit, git push, and ArgoCD updates the Envoy Gateway SecurityPolicy automatically.
# ./install.sh fills this in on first install (./install.sh configure to change it).
# Empty = closed (HTTP 403). Bare IPs become /32 (IPv4) or /128 (IPv6).
# Allow everyone (not recommended): add - 0.0.0.0/0
# To expose a specific app publicly, attach a SecurityPolicy (defaultAction: Allow) to its HTTPRoute.
trustedIPs:
  allowed: []
EOF
  fi
  A="$KSTACK_ALLOWED_IPS" yq -i '.trustedIPs.allowed = (strenv(A) | split(",") | map(sub("^[[:space:]]+"; "") | sub("[[:space:]]+$"; "")) | map(select(. != "")))' "$TRUSTED_IPS"
  # 2. argocd/: ArgoCD follows your fork
  R="$origin" B="$branch" yq -i '.spec.source.repoURL = strenv(R) | .spec.source.targetRevision = strenv(B)' "$APP"
  local f
  for f in "$ROOT"/argocd/applications/*/appset.yaml; do
    R="$origin" B="$branch" yq -i '
      (.spec.generators[0] | select(has("git")) | .git) |= (.repoURL = strenv(R) | .revision = strenv(B)) |
      .spec.template.spec.source.repoURL = strenv(R) | .spec.template.spec.source.targetRevision = strenv(B)' "$f"
  done
  # 3. components: entries of the list in the platform ApplicationSet
  if [ "$KSTACK_CILIUM" = true ] && ! component_enabled cilium "$(enabled_components)"; then
    yq -i '.spec.generators[0].list.elements += [{"app": "cilium", "namespace": "kube-system", "stage": "1"}]' "$APPSET"
    IP="$KSTACK_IP" yq -i '.cilium.k8sServiceHost = strenv(IP) | .cilium.k8sServicePort = 6443 |
      .cilium.ipam = {"mode": "cluster-pool", "operator": {"clusterPoolIPv4PodCIDRList": ["10.42.0.0/16"]}}' "$CONFIG"
  fi
  # k3s & co already run a metrics-server: do not deploy ours
  if foreign_metrics_server; then
    yq -i 'del(.spec.generators[0].list.elements[] | select(.app == "metrics-server"))' "$APPSET"
  fi
  if [ "$tls" != selfsigned ]; then
    info "Let's Encrypt HTTP-01: *.$dom must point to $KSTACK_IP, port 80 open from the Internet"
  fi

  # 4. commit and push (after a confirmation when someone is at the terminal)
  if [ -z "$(git -C "$ROOT" status --porcelain -- cluster.yaml trusted-ips.yaml argocd)" ]; then
    ok "nothing to change"
    return 0
  fi
  info "changes to your fork:"
  git -C "$ROOT" --no-pager diff --stat
  git -C "$ROOT" --no-pager diff -- cluster.yaml trusted-ips.yaml argocd/app-of-apps.yaml
  if [ -z "${KSTACK_YES:-}" ] && can_prompt; then
    local answer
    read -r -p "  ${COLOR_PROMPT}Commit and push to ${origin} (${branch})?${COLOR_STDERR_RESET} [Y/n]: " answer </dev/tty || true
    case "${answer:-y}" in
      y|Y|yes) ;;
      *) die "nothing pushed. Your edited fork is in $ROOT: push it, then run ./install.sh there" ;;
    esac
  fi
  push_fork "$branch" "kinops: my settings (domain $dom)" cluster.yaml trusted-ips.yaml argocd
  ok "pushed: $(git -C "$ROOT" log -1 --format='%h %s')"
}
# push_fork BRANCH MESSAGE PATH...: commit PATHs, push to the fork (GIT_USERNAME/GIT_TOKEN if set)
push_fork() {
  local branch=$1 message=$2 auth=()
  shift 2
  git -C "$ROOT" add -- "$@"
  git -C "$ROOT" -c user.name="${GIT_AUTHOR_NAME:-kinops}" -c user.email="${GIT_AUTHOR_EMAIL:-kinops@localhost}" \
    commit -qm "$message" -- "$@" || die "git commit failed"
  if [ -n "${GIT_TOKEN:-}" ]; then
    auth=(-c "http.extraheader=Authorization: Basic $(printf '%s:%s' "${GIT_USERNAME:-git}" "$GIT_TOKEN" | b64)")
  fi
  # ${auth[@]+...}: expands to nothing when auth is empty (bash 3.2 + set -u)
  git -C "$ROOT" ${auth[@]+"${auth[@]}"} push -q origin "HEAD:$branch" \
    || die "push failed (write access to $(repo)? set GIT_USERNAME/GIT_TOKEN). Your edited fork is in $ROOT"
}

# ---------------------------------------------------------------- first app (end of install, or ./install.sh first-app)
# Your image as an app: helm/apps/<name>/ = a copy of examples/app-template/frontend with your image, port and host,
# pushed to your fork; the apps ApplicationSet deploys it. try.sh has no fork to push to: same files, kept in its
# clone (helm/apps/<name>/, never pushed), and one Application renders that example from our repo with these
# values (helm.valuesObject). No terminal and no KSTACK_FIRST_APP: skipped.
EXAMPLE=examples/app-template/frontend
FIRST_APP_IMAGE=excalidraw/excalidraw:latest@sha256:f7ee194addd607bf831d2af0f0a34463dd4225e426cf35199ef0b12a803398e9   # whiteboard, port 80, no state (no versioned tags: pinned by digest)
# confirm CURRENT "Question" y|n: a yes/no question ([Y/n] or [y/N]). CURRENT (an env var) answers it,
# so does the default with KSTACK_YES=1 or without a terminal.
confirm() {
  local answer=$1 hint='[y/N]'
  [ "$3" = n ] || hint='[Y/n]'
  if [ -z "$answer" ] && [ -z "${KSTACK_YES:-}" ] && can_prompt; then
    read -r -p "  ${COLOR_PROMPT}$2${COLOR_STDERR_RESET} $hint: " answer </dev/tty || true
  fi
  case "${answer:-$3}" in
    y|Y|yes|true|1) return 0 ;;
    *) return 1 ;;
  esac
}
# ask_valid CURRENT "Question" DEFAULT CHECK: ask again until "CHECK <answer>" passes (it prints why not).
# Without a terminal (or with KSTACK_YES=1) a bad answer is fatal.
ask_valid() {
  local answer=$1 why
  while :; do
    answer=$(ask "$answer" "$2" "$3")
    if why=$("$4" "$answer"); then
      printf '%s' "$answer"
      return 0
    fi
    if [ -n "${KSTACK_YES:-}" ] || ! can_prompt; then
      die "$2: $why"
    fi
    printf '  %s%s%s\n' "$COLOR_FATAL" "$why" "$COLOR_STDERR_RESET" >&2
    answer=""
  done
}
# repo/image:tag[@sha256:digest], optional registry (with a port): traefik/whoami:v1.10, nginx:1.27, ghcr.io/me/app:1.0
check_image() {
  local re='^[a-z0-9]+([._-][a-z0-9]+)*(:[0-9]+)?(/[a-z0-9]+([._-][a-z0-9]+)*)*:[A-Za-z0-9_][A-Za-z0-9._-]{0,127}(@sha256:[a-f0-9]{64})?$'
  [[ "$1" =~ $re ]] || { echo "'$1' is not repo/image:tag (e.g. traefik/whoami:v1.10)"; return 1; }
}
check_port() {
  local re='^[0-9]{1,5}$'
  if [[ "$1" =~ $re ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; then
    return 0
  fi
  echo "'$1' is not a port (1-65535)"
  return 1
}
# The name is also the namespace and the ArgoCD application: not one of the platform's
check_name() {
  local re='^[a-z0-9]([-a-z0-9]{0,51}[a-z0-9])?$'
  [[ "$1" =~ $re ]] || { echo "'$1': lowercase letters, digits and -, 53 characters max"; return 1; }
  case "$1" in
    default|kube-*) echo "'$1' is a Kubernetes namespace"; return 1 ;;
  esac
  if [ -e "$ROOT/helm/apps/$1" ] || component_enabled "$1" "$(enabled_components)" \
     || yq -r '.spec.generators[0].list.elements[].namespace' "$APPSET" | grep -qx -- "$1"; then
    echo "'$1' is taken (helm/apps/$1, a component or its namespace)"
    return 1
  fi
  scan_old_install
  if [ "$(ns_owner "$1")" = foreign ]; then
    echo "namespace '$1' already exists and was not created by kinops: pick another name"
    return 1
  fi
}
# The Gateway has one HTTPS listener per global.gatewayHosts entry: <entry>.<domain>
check_host() {
  local d label re='^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$'
  d=$(cfg .global.domain)
  label=${1%".$d"}
  if [ "$label" = "$1" ] || ! [[ "$label" =~ $re ]]; then
    echo "'$1' must be <name>.$d (<name>: lowercase letters, digits and -)"
    return 1
  fi
  if L="$label" yq -e '.global.gatewayHosts // [] | any_c(. == strenv(L))' "$CONFIG" >/dev/null 2>&1; then
    echo "$1 is taken (\"$label\" is already in global.gatewayHosts, $CONFIG)"
    return 1
  fi
}
# first_app = ask_app -> write_app -> deploy_push (your fork) or deploy_demo (try.sh) -> wait + print the links.
# The helpers share first_app's local variables (image, repo, tag, port, name, route, host, label, dir).
first_app() {
  local d later image repo tag port name route=n host="" label="" dir apps resync="" header rc=0
  d=$(cfg .global.domain)
  later="$(self_cmd) first-app"
  if [ -n "${KSTACK_DEMO:-}" ]; then
    later="curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh | bash -s first-app"
  fi
  section "First app"
  if ! confirm "${KSTACK_FIRST_APP:-}" "Deploy your first app?" n; then
    printf ' Later: %s\n' "$later"
    return 0
  fi
  ask_app
  write_app
  apps=$name
  if [ "$route" = y ]; then
    apps="envoy-gateway $name"   # its Gateway gets the HTTPS listener
  fi
  if [ -n "${KSTACK_DEMO:-}" ]; then
    deploy_demo
    resync=1   # the components' spec changed (gatewayHosts): wait_apps syncs them
  else
    deploy_push
  fi

  printf -v header ' Deploying %s%s' "$name" "${COLOR_DIM} (Ctrl+C is safe: ArgoCD keeps going)${COLOR_RESET}"
  if [ -z "$TTY" ]; then
    printf '%s\n' "$header"
  fi
  wait_apps "$apps" "$resync" "$header" only || rc=1
  if [ "$rc" -eq 0 ]; then section "$name is live"; else section "$name"; fi
  if [ "$route" = y ]; then
    printf '  %s%-8s%s %s\n' "$COLOR_BOLD" "URL" "$COLOR_RESET" "https://$host"
    app_hosts_hint "$host" "$name"
  else
    printf ' %s%-8s%s %s\n' "$COLOR_BOLD" URL "$COLOR_RESET" \
      "kubectl -n $name port-forward svc/$name 8080:$port  ->  http://localhost:8080"
  fi
  return $rc
}

# ask_app: checks ArgoCD is there, then asks image, port, name, route and host
ask_app() {
  local need=applicationset/apps install_cmd   # a real install: the "apps" ApplicationSet picks up the push
  install_cmd="$(self_cmd)"
  if [ -n "${KSTACK_DEMO:-}" ]; then
    need=crd/applications.argoproj.io   # the demo applies the app itself: only ArgoCD
    install_cmd="curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh | bash"
  fi
  kubectl -n argocd get "$need" >/dev/null 2>&1 \
    || die "no ArgoCD on kubectl context $(active_context) ($need missing): install first ($install_cmd)"

  image=$(ask_valid "${KSTACK_APP_IMAGE:-}" "Container image, repo/image:tag" "$FIRST_APP_IMAGE" check_image) || exit 1
  repo=${image%@*}
  repo=${repo%:*}
  tag=${image#"$repo:"}   # keeps @sha256:... (the chart writes repository:tag)
  port=$(ask_valid "${KSTACK_APP_PORT:-}" "Port the app listens on" 80 check_port) || exit 1
  name=${repo##*/}         # ghcr.io/me/my_app -> my-app
  name=${name//[._]/-}
  name=${name:0:53}
  name=$(ask_valid "${KSTACK_APP_NAME:-}" "App name" "${name%-}" check_name) || exit 1
  if confirm "${KSTACK_APP_ROUTE:-}" "Expose it over HTTPS (HTTPRoute)?" y; then
    route=y
    host=$(ask_valid "${KSTACK_APP_HOST:-}" "Host" "$name.$d" check_host) || exit 1
    label=${host%".$d"}
  fi
}

# write_app: helm/apps/<name>/ (Chart.yaml from the example + a minimal values.yaml), and the HTTPS listener
# in cluster.yaml (global.gatewayHosts)
write_app() {
  local comment
  dir=$ROOT/helm/apps/$name
  mkdir -p "$dir"
  cp "$ROOT/$EXAMPLE/Chart.yaml" "$dir/"
  N="$name" C="Your first app (install.sh first-app), copied from $EXAMPLE" \
    yq -i '.name = strenv(N) | . head_comment = strenv(C)' "$dir/Chart.yaml"
  comment="$image, no URL. To expose it: add \"$name\" to global.gatewayHosts (cluster.yaml), route.main.enabled: true"
  if [ "$route" = y ]; then
    comment="$image at https://$host (\"$label\" is in global.gatewayHosts, cluster.yaml)"
    L="$label" yq -i '.global.gatewayHosts |= ((. // []) + [strenv(L)] | unique)' "$CONFIG"
  fi
  # The strict minimum: your image, 1 replica, its Service (+ the HTTPRoute if asked).
  # No probes (the chart's default TCP probes break apps like postgres), no resources.
  {
    printf '# %s\n' "$comment"
    cat <<EOF
app-template:
  controller:
    replicas: 1
    containers:
      main:
        image:
          repository: $repo
          tag: "$tag"
        probes:
          liveness: {enabled: false}
          readiness: {enabled: false}
          startup: {enabled: false}
  service:
    main:
      ports:
        http:
          port: $port
EOF
    if [ "$route" = y ]; then
      cat <<EOF
  route:
    main:
      enabled: true
      kind: HTTPRoute
      parentRefs:
        - {group: gateway.networking.k8s.io, kind: Gateway, name: envoy-gateway, namespace: envoy-gateway, sectionName: https-$label}
      rules:
        - backendRefs: [{identifier: main, port: $port}]
EOF
    fi
  } >"$dir/values.yaml"
}

# deploy_push (real install): git push to your fork, then make ArgoCD pick it up now
deploy_push() {
  local paths=("helm/apps/$name")
  if [ "$route" = y ]; then
    paths+=(cluster.yaml)
  fi
  busy GitOps "pushing helm/apps/$name..."
  push_fork "$(rev)" "feat: first app $name ($image)" "${paths[@]}"
  # ArgoCD polls Git every 3 min: refresh now
  kubectl -n argocd annotate applicationset apps argocd.argoproj.io/application-set-refresh=true --overwrite >/dev/null 2>&1 || true
  if [ "$route" = y ]; then
    sync_gateway "$(git -C "$ROOT" rev-parse HEAD)"
  fi
  step GitOps "pushed $(git -C "$ROOT" log -1 --format='%h %s')"
}

# sync_gateway SHA: the app is only reachable once Envoy Gateway has its HTTPS listener (new gatewayHosts).
# The platform ApplicationSet has no auto-sync: wait until envoy-gateway sees SHA, sync it (3 tries max), 3 min max.
sync_gateway() {
  local sha=$1 st synced=0 t=$SECONDS
  while [ $(( SECONDS - t )) -lt 180 ]; do
    if [ $(( (SECONDS - t) % 30 )) -lt 2 ]; then   # ArgoCD may have read Git just before the push
      kubectl -n argocd annotate application envoy-gateway argocd.argoproj.io/refresh=normal --overwrite >/dev/null 2>&1 || true
    fi
    # "<revision> <sync status> <operation in progress>"
    st=$(kubectl -n argocd get application envoy-gateway \
      -o jsonpath='{.status.sync.revision} {.status.sync.status} {.operation.sync}' 2>/dev/null) || st=""
    case "$st" in
      "$sha Synced ") return 0 ;;
      "$sha OutOfSync ")
        if [ "$synced" -lt 3 ]; then
          kubectl -n argocd patch application envoy-gateway --type merge \
            -p '{"operation":{"initiatedBy":{"username":"kinops-install"},"sync":{"prune":true}}}' >/dev/null 2>&1 || true
          synced=$((synced + 1))
        fi ;;
    esac
    sleep 2
  done
}

# deploy_demo (try.sh, nothing is pushed): apply what a push would have produced
deploy_demo() {
  busy GitOps "applying $name..."
  # 1. The root Application: its kustomize patch gives every component global.gatewayHosts (now with the new host)
  L=$(yq -o=json -I=0 '.global.gatewayHosts' "$CONFIG") yq -i '
    (.spec.source.kustomize.patches[] | select(.target.name == null) | .patch) |= (from_json
      | (.[] | select(.path == "/spec/template/spec/source/helm/valuesObject") | .value.global.gatewayHosts) = (strenv(L) | from_json)
      | to_json(0))' "$APP"
  kubectl apply -f "$APP" >/dev/null 2>&1 || kubectl apply -f "$APP" >/dev/null   # 2nd try shows the error
  if [ "$route" = y ]; then   # wait for it to reach envoy-gateway (wait_apps then syncs it)
    local t=$SECONDS
    until kubectl -n argocd get application envoy-gateway -o jsonpath='{.spec.source.helm.valuesObject.global.gatewayHosts}' \
        2>/dev/null | grep -q "\"$label\"" || [ $(( SECONDS - t )) -ge 120 ]; do
      sleep 2
    done
  fi
  # 2. The app: the Application the "apps" ApplicationSet would make (its template), with the example chart
  #    from our repo and your values inline (helm.valuesObject)
  N="$name" R="$(repo)" B="$(rev)" P="$EXAMPLE" V="$dir/values.yaml" yq '.spec.template | {
    "apiVersion": "argoproj.io/v1alpha1", "kind": "Application",
    "metadata": {"name": strenv(N), "namespace": "argocd", "finalizers": .metadata.finalizers},
    "spec": (.spec | .source.repoURL = strenv(R) | .source.targetRevision = strenv(B) | .source.path = strenv(P)
      | .source.helm.releaseName = strenv(N) | .source.helm.valuesObject = load(strenv(V)) | .destination.namespace = strenv(N))}' \
    "$ROOT/argocd/applications/apps/appset.yaml" >"$dir/.application.yaml"
  kubectl apply -f "$dir/.application.yaml" >/dev/null 2>&1 || kubectl apply -f "$dir/.application.yaml" >/dev/null
  rm -f "$dir/.application.yaml"
  step GitOps "applied $name (demo: nothing pushed)"
}

# ---------------------------------------------------------------- uninstall
# Removes everything the platform created, deterministically (does not depend on ArgoCD pruning:
# ArgoCD manages itself and can take itself down first). Asks first: the data in the volumes is lost.
# delete_objects "<components>" NAMESPACE RESOURCE...: objects of these components (NAMESPACE empty = cluster-wide),
# found by their ArgoCD tracking annotation or their Helm instance label
delete_objects() {
  local comps=$1 ns=$2 r o app inst
  shift 2
  for r in "$@"; do
    while IFS='|' read -r o app inst; do
      if component_enabled "${app%%:*}" "$comps" || component_enabled "$inst" "$comps"; then
        kubectl ${ns:+-n "$ns"} delete "$r" "$o" --ignore-not-found --wait=false >/dev/null 2>&1 || true
      fi
    done < <(kubectl ${ns:+-n "$ns"} get "$r" -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.annotations.argocd\.argoproj\.io/tracking-id}|{.metadata.labels.app\.kubernetes\.io/instance}{"\n"}{end}' 2>/dev/null)
  done
}
# orphan_app NAME: remove an Application without deleting its resources (no finalizer: ArgoCD keeps them)
orphan_app() {
  kubectl -n argocd patch application "$1" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || return 0
  kubectl -n argocd delete application "$1" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
}
# delete_apps TITLE TIMEOUT APP...: delete Applications through ArgoCD (their finalizer: ArgoCD deletes their
# resources first) and wait until they are gone. After TIMEOUT seconds: warn, drop their finalizer (the
# resources left are deleted with their namespace).
delete_apps() {
  local title=$1 timeout=$2 start=$SECONDS app present
  shift 2
  [ $# -gt 0 ] || return 0
  local left=("$@") still=() total=$#
  busy "$title" "deleting $total apps through ArgoCD (it deletes their workloads)..."
  kubectl -n argocd delete applications "$@" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  while :; do
    present=$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null) || true
    still=()
    for app in "${left[@]}"; do
      if grep -qx -- "$app" <<<"$present"; then
        still+=("$app")
      else
        clear_busy_line
        printf '  %sOK%s   %-20s deleted %s(%s)%s\n' "$COLOR_OK" "$COLOR_RESET" "$app" \
          "$COLOR_DIM" "$(duration $(( SECONDS - start )))" "$COLOR_RESET"
      fi
    done
    if [ ${#still[@]} -eq 0 ]; then
      break
    fi
    if [ ${#still[@]} -ne ${#left[@]} ]; then
      busy "$title" "waiting for ${still[*]}..."
      STEP_START=$start
    fi
    left=("${still[@]}")
    if [ $(( SECONDS - start )) -ge "$timeout" ]; then
      warn "$title: ${left[*]} still not deleted after ${timeout}s (kubectl -n argocd get applications):" \
        "what is left goes with the namespaces"
      for app in "${left[@]}"; do
        orphan_app "$app"
      done
      break
    fi
    sleep 2
  done
  STEP_START=$start
  step "$title" "$(( total - ${#still[@]} ))/$total deleted through ArgoCD"
}
# ns_leftovers NS...: what is still in these namespaces (KSTACK_VERBOSE=1)
ns_leftovers() {
  local n
  [ -n "${KSTACK_VERBOSE:-}" ] || return 0
  for n in "$@"; do
    if kubectl get ns "$n" >/dev/null 2>&1; then
      info "left in $n: $(kubectl -n "$n" get pods --no-headers 2>/dev/null | grep -c .) pods, $(kubectl -n "$n" get pvc --no-headers 2>/dev/null | grep -c .) PVCs [$(kubectl -n "$n" get pvc -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)], $(kubectl -n "$n" get secrets --no-headers 2>/dev/null | grep -c .) secrets, $(kubectl -n "$n" get configmaps --no-headers 2>/dev/null | grep -c .) configmaps"
    else
      info "left in $n: namespace gone"
    fi
  done
}
# Removes, through ArgoCD, what kinops created; asks first. Only the namespaces kinops created are deleted
# (label kinops.dev/managed=true, or deployed by an older kinops). Kept: CRDs (deleting one deletes its
# objects in the whole cluster), Cilium (the cluster's CNI) and every other namespace.
uninstall() {
  local releases=() comps answer corefile r n o app ns owner line opt
  local owned=() kept=() workload_ns=() apps_work=() apps_ops=() apps_orphan=() volumes=() crds=()
  local operators=" cert-manager cnpg-system external-secrets openebs "
  local timeout=${KSTACK_UNINSTALL_TIMEOUT:-300}   # seconds per phase
  kubectl version --request-timeout=10s >/dev/null 2>&1 || die "no reachable cluster in kubectl context $(active_context)"
  # Components: the platform ApplicationSet list + helm/apps/*
  while read -r r; do releases+=("$r"); done < <(enabled_components | grep -vx cilium)
  comps=$(printf '%s\n' "${releases[@]}")

  # Namespaces kinops created, decided now (the Applications of an older install still exist)
  scan_old_install
  for n in $(kinops_namespaces); do
    case $(ns_owner "$n") in
      kinops) owned+=("$n") ;;
      foreign) kept+=("$n") ;;
    esac
  done
  for n in ${owned[@]+"${owned[@]}"}; do
    [[ "$operators" == *" $n "* ]] || workload_ns+=("$n")
  done
  # Applications made by the ApplicationSets: deleted through ArgoCD, workloads first, operators last.
  # argocd, app-of-apps, cilium and Applications not made by an ApplicationSet: removed, resources kept.
  while IFS='|' read -r app ns owner; do
    case "$app" in
      ""|argocd|app-of-apps|cilium) continue ;;
    esac
    if [ "$owner" != ApplicationSet ]; then
      apps_orphan+=("$app")
    elif [[ "$operators" == *" $ns "* ]]; then
      apps_ops+=("$app")
    else
      apps_work+=("$app")
    fi
  done < <(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.destination.namespace}|{.metadata.ownerReferences[0].kind}{"\n"}{end}' 2>/dev/null)

  # Nothing from kinops in this context: refuse to touch a foreign cluster (e.g. another ArgoCD)
  if [ ${#owned[@]} -eq 0 ] && [ -z "$(kubectl get ns -l "$NS_LABEL=true" -o name 2>/dev/null)" ]; then
    die "kinops is not installed in kubectl context $(active_context) (nothing removed)"
  fi

  # 0. Show what goes away, then ask (KSTACK_YES=1: no question)
  section "Uninstall"
  info "This deletes, on $(active_context):"
  # One row per namespace: its pods and its volumes (PVCs: their data is lost)
  printf '  %s%-22s %6s %6s %10s%s\n' "$COLOR_BOLD" NAMESPACE PODS PVCS STORAGE "$COLOR_RESET"
  for n in ${owned[@]+"${owned[@]}"}; do
    printf '  %-22s %6s %s\n' "$n" "$(kubectl -n "$n" get pods --no-headers 2>/dev/null | grep -c .)" \
      "$(kubectl -n "$n" get pvc --no-headers -o custom-columns=S:.spec.resources.requests.storage 2>/dev/null \
        | awk '{v=$1+0; if ($1 ~ /Mi$/) v/=1024; if ($1 ~ /Ti$/) v*=1024; n++; t+=v}
               END {if (n) printf "%6d %8.1fGi", n, t; else printf "%6d %10s", 0, "-"}')"
  done
  if [ ${#owned[@]} -eq 0 ]; then
    printf '  %-22s\n' none
  fi
  printf '  + ArgoCD, its Applications and the cluster-wide objects of the components\n'
  for n in ${kept[@]+"${kept[@]}"}; do
    printf '  %skept: namespace %s (not created by kinops)%s\n' "$COLOR_DIM" "$n" "$COLOR_RESET"
  done
  if [ ${#apps_orphan[@]} -gt 0 ]; then
    printf '  %skept: the resources of the Applications %s (not made by kinops)%s\n' \
      "$COLOR_DIM" "${apps_orphan[*]}" "$COLOR_RESET"
  fi
  printf '  %skept: CRDs, Cilium, your other namespaces%s\n' "$COLOR_DIM" "$COLOR_RESET"
  answer=$(ask "${KSTACK_YES:+yes}" "Delete all of this? yes/no" no)
  case "$answer" in
    y|Y|yes) ;;
    *) die "nothing removed" ;;
  esac

  # 1. Nothing may re-create an Application: app-of-apps (it re-creates the ApplicationSets), then the
  #    ApplicationSets (orphan: their Applications stay, deleted below). Then argocd (ArgoCD keeps running),
  #    cilium and the Applications not made by kinops: removed, their resources kept.
  busy ArgoCD "stopping app-of-apps and the ApplicationSets..."
  orphan_app app-of-apps
  kubectl -n argocd delete applicationsets --all --cascade=orphan --wait=true --timeout=60s >/dev/null 2>&1 || true
  for o in argocd cilium ${apps_orphan[@]+"${apps_orphan[@]}"}; do
    orphan_app "$o"
  done
  # No more auto-sync (self-heal would undo the annotations below)
  for o in ${apps_work[@]+"${apps_work[@]}"} ${apps_ops[@]+"${apps_ops[@]}"}; do
    kubectl -n argocd patch application "$o" --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null 2>&1 || true
  done
  # CRDs stay: ArgoCD keeps, when it deletes an app, what has Delete=false (restored once ArgoCD is gone)
  while IFS='|' read -r o opt; do
    kubectl annotate crd "$o" --overwrite "argocd.argoproj.io/sync-options=${opt:+$opt,}Delete=false" >/dev/null 2>&1 \
      && crds+=("$o|$opt")
  done < <(kubectl get crd -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.annotations.argocd\.argoproj\.io/tracking-id}|{.metadata.annotations.argocd\.argoproj\.io/sync-options}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' '$2 != "" && $3 !~ /Delete=false/ {print $1 "|" $3}')
  if [ "$(kubectl -n argocd get statefulset argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" != 1 ] \
     && [ $(( ${#apps_work[@]} + ${#apps_ops[@]} )) -gt 0 ]; then
    warn "the ArgoCD application controller is not running: its apps go with their namespaces"
    timeout=0
  fi
  step ArgoCD "app-of-apps and ApplicationSets removed"

  # 2. The workload apps, through ArgoCD. Then the volumes left in their namespaces, while the storage
  #    provisioner (OpenEBS) still runs and frees the disk.
  delete_apps Apps "$timeout" ${apps_work[@]+"${apps_work[@]}"}
  ns_leftovers ${workload_ns[@]+"${workload_ns[@]}"}
  if [ ${#workload_ns[@]} -gt 0 ]; then
    while read -r line; do
      if [ -n "$line" ]; then
        volumes+=("$line")
      fi
    done < <(for n in "${workload_ns[@]}"; do
               kubectl -n "$n" get pvc -o name 2>/dev/null | sed "s#^.*/#$n/#"
             done)
  fi
  if [ ${#volumes[@]} -gt 0 ]; then
    busy Volumes "deleting ${#volumes[@]} volumes..."
    for o in "${volumes[@]}"; do
      kubectl -n "${o%%/*}" delete pvc "${o#*/}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
    for o in "${volumes[@]}"; do
      kubectl -n "${o%%/*}" wait --for=delete "pvc/${o#*/}" --timeout="$(( timeout > 0 ? timeout : 1 ))s" >/dev/null 2>&1 \
        || warn "volume $o still there after ${timeout}s: it goes with its namespace"
    done
    step Volumes "${#volumes[@]} deleted (${volumes[*]})"
  fi

  # 3. The operators last (cert-manager, CloudNativePG, External Secrets, OpenEBS): they cleared the
  #    finalizers of their own objects above
  delete_apps Operators "$timeout" ${apps_ops[@]+"${apps_ops[@]}"}

  # 4. ArgoCD itself
  busy ArgoCD "removing..."
  for o in $(kubectl -n argocd get applications,appprojects -o name 2>/dev/null); do
    kubectl -n argocd patch "$o" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  kubectl -n argocd delete applications,appprojects --all --wait=false >/dev/null 2>&1 || true
  helm uninstall argocd -n argocd --wait --timeout "$(( timeout > 0 ? timeout : 60 ))s" >/dev/null 2>&1 || true
  for o in ${crds[@]+"${crds[@]}"}; do
    if [ -n "${o#*|}" ]; then
      kubectl annotate crd "${o%%|*}" --overwrite "argocd.argoproj.io/sync-options=${o#*|}" >/dev/null 2>&1 || true
    else
      kubectl annotate crd "${o%%|*}" argocd.argoproj.io/sync-options- >/dev/null 2>&1 || true
    fi
  done
  step ArgoCD removed

  # 5. Webhooks and API services first: left without their pods they break the API server for those kinds
  #    (and the namespace deletion below). Then what the components put in kube-system (metrics-server...).
  delete_objects "$comps" "" validatingwebhookconfigurations mutatingwebhookconfigurations apiservices
  delete_objects "$comps" kube-system deploy ds sts svc sa cm secret role rolebinding pdb servicemonitors

  # 6. The namespaces kinops created, with what is left in them (secrets...)
  if [ ${#owned[@]} -gt 0 ]; then
    ns_leftovers "${owned[@]}"
    busy Namespaces "deleting ${owned[*]}..."
    kubectl delete ns "${owned[@]}" --ignore-not-found --wait=true --timeout="$(( timeout > 0 ? timeout : 60 ))s" >/dev/null 2>&1 || true
    # Still stuck on a finalizer (its operator is gone): clear it, only in these namespaces, then again
    for n in "${owned[@]}"; do
      kubectl get ns "$n" >/dev/null 2>&1 || continue
      warn "namespace $n stuck terminating: clearing the finalizers left in it"
      for r in $(kubectl api-resources --namespaced --verbs=list -o name 2>/dev/null); do
        for o in $(kubectl -n "$n" get "$r" -o name 2>/dev/null); do
          kubectl -n "$n" patch "$o" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
        done
      done
    done
    if kubectl delete ns "${owned[@]}" --ignore-not-found --wait=true --timeout=2m >/dev/null 2>&1; then
      step Namespaces "${#owned[@]} deleted"
    else
      warn "some namespaces are still terminating: kubectl get ns ${owned[*]}"
    fi
  fi
  for n in ${kept[@]+"${kept[@]}"}; do
    info "$n: kept (not created by kinops)"
  done

  # 7. The other cluster-wide objects of the components (ClusterRoles, ClusterIssuers, StorageClasses...), CRDs kept
  busy Cleanup "cluster-wide objects of the components..."
  # shellcheck disable=SC2046 # one resource name per word
  delete_objects "$comps" "" $(kubectl api-resources --namespaced=false --verbs=list,delete -o name 2>/dev/null \
    | grep -vxE 'customresourcedefinitions.apiextensions.k8s.io|namespaces|persistentvolumes')

  # 8. Volumes whose claim was in those namespaces and that are still there (Retain policy, provisioner gone)
  if [ ${#owned[@]} -gt 0 ]; then
    for o in $(kubectl get pv -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.claimRef.namespace}{"\n"}{end}' 2>/dev/null); do
      component_enabled "${o#*|}" "$(printf '%s\n' "${owned[@]}")" || continue
      kubectl patch pv "${o%%|*}" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
      kubectl delete pv "${o%%|*}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
  fi

  # 9. CoreDNS: drop the *.<domain> -> Envoy Gateway rewrite added by internal_dns
  corefile=$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null) || true
  if grep -q "platform internal-dns" <<<"$corefile"; then
    kubectl -n kube-system create configmap coredns --from-literal=Corefile="$(grep -v "platform internal-dns" <<<"$corefile")" \
      --dry-run=client -o yaml | kubectl -n kube-system apply -f - >/dev/null 2>&1 || true
    kubectl -n kube-system rollout restart deployment coredns >/dev/null 2>&1 || true
  fi
  step Cleanup "cluster-wide objects, CoreDNS"
  remove_etc_hosts
  rm -f "$ROOT/kstack-access.txt"
  ok "done (kept: CRDs, Cilium, your other namespaces)"
}

command -v yq >/dev/null 2>&1 || die "yq (mikefarah, v4) is required"
# install / configure / uninstall: select_kube_context asks the kubectl context (not again when try.sh /
# scripts/install.sh exported KSTACK_CONTEXT). Other commands: KSTACK_CONTEXT if set, else the current context.
case "$CMD" in
  doctor) doctor ;;
  install) header; select_kube_context install; setup; install; [ -n "${KSTACK_DEMO:-}" ] || first_app ;;   # try.sh asks it last
  configure) header; select_kube_context configure; setup force; install; first_app ;;
  first-app) KSTACK_FIRST_APP=${KSTACK_FIRST_APP-y}; first_app ;;   # asked for: no "Deploy?" question
  uninstall) header; select_kube_context uninstall; uninstall ;;
  password) password "$PW_APP" ;;
esac
