#!/usr/bin/env bash
# kinops Community TRY: a disposable demo on your current cluster, zero questions.
#   curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh | bash -s uninstall
#     removes everything the demo created (volumes included, asks first), then ~/kinops-try
#   curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh | bash -s first-app
#     deploys your own image (also asked at the end; KSTACK_FIRST_APP, KSTACK_APP_*: see install.sh)
# Uses the public repo on main (ArgoCD follows main; pin a release with KSTACK_REF=vX.Y.Z),
# <node-ip>.sslip.io and self-signed certs. For real use: https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh
# Overrides: KSTACK_CONTEXT (kubectl context, else asked: arrows + Enter), KSTACK_IP, KSTACK_REF, KSTACK_ALLOWED_IPS,
# KSTACK_YES=1 (no question: current context). Requires kubectl, helm, git (yq is fetched if missing).
set -euo pipefail
KSTACK_PWD=$PWD   # where the user runs this: install.sh prints the commands relative to it
REPO=${KSTACK_SOURCE:-https://github.com/kinopshq/core}
REF=${KSTACK_REF:-main}
DIR=${KSTACK_DIR:-$HOME/kinops-try}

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
if [[ "$REF" == v* ]]; then
  printf '%skinops%s %s· Community %s%s\n' "$COLOR_TITLE" "$COLOR_RESET" "$COLOR_DIM" "$REF" "$COLOR_RESET"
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

# Our public repo at $REF, in $DIR/src (updated if already there)
if [ -d "$DIR/src/.git" ]; then
  git -C "$DIR/src" fetch -q origin "$REF" && git -C "$DIR/src" checkout -qf FETCH_HEAD
else
  mkdir -p "$DIR"
  git -c advice.detachedHead=false clone -q --depth 1 -b "$REF" "$REPO" "$DIR/src"
fi
cd "$DIR/src"
APPSET=argocd/applications/platform/appset.yaml

# ---------------------------------------------------------------- uninstall
# install.sh uninstall removes everything the platform created (it asks first), then the demo files go too.
if [ "${1:-}" = uninstall ]; then
  bash install.sh uninstall
  info "removing $DIR (the demo files)"
  case "$DIR" in
    ""|/|"$HOME"|"$HOME/") die "refusing to delete $DIR" ;;
  esac
  cd /
  rm -rf -- "$DIR"
  ok "deleted $DIR"
  exit 0
fi

# ---------------------------------------------------------------- demo settings (local only, never pushed)
section "Demo setup"
ip=${KSTACK_IP:-$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')}
dom=$ip.sslip.io
info "demo on context $(active_context), https://*.$dom, release $REF"
# A demo has no fork: ArgoCD reads OUR public repo at $REF (its cluster.yaml says example.com).
# So, and ONLY in this demo, the root Application pins $REF and overrides global.domain.
# A real install has none of this: ./install.sh writes your settings into your fork.
D="$dom" yq -i '.global.domain = strenv(D)' cluster.yaml
# Platform UIs (ArgoCD, Grafana, Infisical) only answer these IPs: KSTACK_ALLOWED_IPS, else this machine's
# public IP + the node's private network (kind/minikube: the tunnel reaches Envoy Gateway from there).
allowed=${KSTACK_ALLOWED_IPS:-}
if [ -z "$allowed" ]; then
  public=$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)
  if [[ "$public" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    allowed="$public/32"
  fi
  private='^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)'   # in a variable: bash 3.2 cannot parse ( ) inline
  if [[ "$ip" =~ $private ]]; then
    allowed="${allowed:+$allowed,}${ip%.*}.0/24"
  fi
fi
A="$allowed" yq -i '.global.platformAccess.allowedIPs = (strenv(A) | split(",") | map(gsub(" "; "")) | map(select(. != "")))' cluster.yaml
allowed_json=$(yq -o=json -I=0 '.global.platformAccess.allowedIPs' cluster.yaml)
# Apps added by "first-app" (helm/apps/<name>/, never pushed) keep their HTTPS listener on a re-run
for f in helm/apps/*/values.yaml; do
  [ -f "$f" ] || continue
  S=$(yq -r '.["app-template"].route.main | select(.enabled) | .parentRefs[0].sectionName // ""' "$f")
  if [ -n "$S" ]; then
    S=${S#https-} yq -i '.global.gatewayHosts |= ((. // []) + [strenv(S)] | unique)' cluster.yaml
  fi
done
hosts_json=$(yq -o=json -I=0 '.global.gatewayHosts' cluster.yaml)
# k3s & co already run a metrics-server: do not deploy ours
if [ -n "$(kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.selector.matchLabels.k8s-app}' 2>/dev/null)" ]; then
  yq -i 'del(.spec.generators[0].list.elements[] | select(.app == "metrics-server"))' "$APPSET"
fi
# Kustomize patches applied by the root Application to the ApplicationSets it creates (JSON patches):
#   - every ApplicationSet: its apps follow $REF and get global.domain = <ip>.sslip.io + global.platformAccess
#     + global.gatewayHosts
#   - "apps": its Git generator reads $REF
#   - "platform": the component list edited above (metrics-server maybe removed)
components=$(yq -o=json -I=0 '.spec.generators[0].list.elements' "$APPSET")
patches=$(cat <<YAML
- target: {kind: ApplicationSet}
  patch:
    - {op: replace, path: /spec/template/spec/source/targetRevision, value: "$REF"}
    - {op: add, path: /spec/template/spec/source/helm/valuesObject, value: {global: {domain: "$dom", platformAccess: {allowedIPs: $allowed_json}, gatewayHosts: $hosts_json}}}
- target: {kind: ApplicationSet, name: apps}
  patch:
    - {op: replace, path: /spec/generators/0/git/revision, value: "$REF"}
- target: {kind: ApplicationSet, name: platform}
  patch:
    - {op: replace, path: /spec/generators/0/list/elements, value: $components}
YAML
)
# Kustomize wants each "patch" as a string: to_json turns each list of operations into one.
REF="$REF" PATCHES="$patches" yq -i '
  .spec.source.targetRevision = strenv(REF) |
  .spec.source.kustomize.patches = (strenv(PATCHES) | from_yaml | (.. style="") | .[].patch |= to_json)
' argocd/app-of-apps.yaml

# ---------------------------------------------------------------- install, next steps, then your first app
# "first-app" on a cluster without the demo (new cluster): install it first
if [ "${1:-}" != first-app ] || ! kubectl -n argocd get application app-of-apps >/dev/null 2>&1; then
  KSTACK_DEMO=1 KSTACK_PWD=$KSTACK_PWD bash install.sh install || exit $?
  raw=https://raw.githubusercontent.com/kinopshq/core/main/scripts
  section "Next steps"
  printf ' %-16s %s\n' "1. Real install" "curl -fsSL $raw/install.sh | bash" "2. More packs" "https://kinops.dev"
  section "Remove"
  printf ' %s\n' "curl -fsSL $raw/try.sh | bash -s uninstall"
fi
# install.sh asks "Deploy your first app?" (KSTACK_FIRST_APP), unless that is what you ran
if [ "${1:-}" = first-app ]; then
  KSTACK_FIRST_APP=${KSTACK_FIRST_APP:-y}
fi
KSTACK_FIRST_APP=${KSTACK_FIRST_APP:-} KSTACK_DEMO=1 KSTACK_PWD=$KSTACK_PWD exec bash install.sh first-app
