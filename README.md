<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/core-logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/core-logo-light.svg">
    <img alt="Core" src="docs/assets/core-logo-dark.svg" width="360">
  </picture>
</h1>

<p align="center">
  <a href="https://github.com/kinopshq/core/actions/workflows/charts-test.yaml"><img src="https://img.shields.io/github/actions/workflow/status/kinopshq/core/charts-test.yaml?branch=main&amp;label=CI" alt="CI"></a>
  <a href="https://github.com/kinopshq/core/releases/latest"><img src="https://img.shields.io/github/v/release/kinopshq/core?color=10b981" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/kinopshq/core?color=2563eb" alt="License: Apache-2.0"></a>
  <a href="https://kinops.dev/docs"><img src="https://img.shields.io/badge/docs-kinops.dev-10b981" alt="Docs: kinops.dev"></a>
</p>

<p align="center"><b>A free, open source GitOps platform for Kubernetes, installed in one command.</b><br>Everything lives in your Git repo and ArgoCD applies it.</p>

## Try it

```bash
curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh | bash
```

## Install

1. [Fork this repo](https://github.com/kinopshq/core/fork).
2. Run the installer (one script). First run asks for your fork, domain and email, commits and pushes:

```bash
curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh | bash
```

Or from your clone: `./install.sh` (`./install.sh configure` to change the answers).

Requirements: a Kubernetes cluster (2 vCPU, 8 GB RAM), `kubectl`, `helm`, `git`.

### Private repo

If your fork is private (GitLab, Gitea, private GitHub...), the installer needs a token to clone and push it.
The same token lets ArgoCD read your app repos of the same owner: give it read access to them too (GitHub: Contents: Read).

1. Create the token:

   | Host | Token | Permissions |
   |---|---|---|
   | GitHub | Fine-grained personal access token | Contents: Read and write |
   | GitLab | Personal or project access token | `read_repository`, `write_repository` |

2. Export it, then run the installer:

   ```bash
   export GIT_USERNAME=<your-user>
   export GIT_TOKEN=<your-token>
   curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh | bash
   ```

## Deploy your app

### 1. In this repo

One folder in `helm/apps/` = one app. Nothing else to set up.

```bash
cp -r examples/app-template/backend helm/apps/my-app
$EDITOR helm/apps/my-app/values.yaml    # image, port, host
git add helm/apps/my-app && git commit -m "feat: add my-app" && git push
```

Or let the installer write, push and deploy it: `./install.sh first-app` (also asked at the end of the install).

More: [docs/BOOTSTRAP-APP.md](docs/BOOTSTRAP-APP.md)

### 2. From your own repo

Create a project and an ApplicationSet in `argocd/applications/apps/my-apps/`.

`app-project.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: my-apps
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "-1"
spec:
  sourceRepos:
    - "*"
  destinations:
    - {namespace: "*", server: https://kubernetes.default.svc}
  clusterResourceWhitelist:
    - {group: "", kind: Namespace}
```

`appset.yaml` (one element = one app):

```yaml
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: my-apps
  namespace: argocd
spec:
  goTemplate: true
  generators:
    - list:
        elements:
          - name: api
            repoURL: https://github.com/me/api.git
            namespace: shop
            path: deploy/helm    # folder of the Helm chart in the repo
          - name: web
            repoURL: https://github.com/me/web.git
            namespace: shop
            path: deploy/helm    # folder of the Helm chart in the repo
  template:
    metadata:
      name: "{{ .name }}"
    spec:
      project: my-apps
      source:
        repoURL: "{{ .repoURL }}"
        targetRevision: main
        path: "{{ .path }}"
      destination:
        server: https://kubernetes.default.svc
        namespace: "{{ .namespace }}"
      syncPolicy:
        automated: {prune: true, selfHeal: true}
        syncOptions: [CreateNamespace=true]
```

Add both to `argocd/applications/apps/kustomization.yaml`, then `git push`:

```yaml
resources:
  - app-project.yaml
  - appset.yaml
  - my-apps/app-project.yaml
  - my-apps/appset.yaml
```

## Trusted IPs

Every HTTPS route on the Gateway is protected by a centralized Envoy Gateway `SecurityPolicy` driven by `trusted-ips.yaml` (fail-closed HTTP 403 when empty; port 80 stays open for Let's Encrypt HTTP-01 and HTTPS redirects).

`./install.sh` auto-detects your IP on first install (`./install.sh configure` to change it). To edit it manually, update `trusted-ips.yaml` and `git push`:

```yaml
trustedIPs:
  allowed:
    - 203.0.113.7/32
```

To expose one specific app publicly while keeping everything else restricted, attach a `SecurityPolicy` with `defaultAction: Allow` to its `HTTPRoute` (see [docs/BOOTSTRAP-APP.md](docs/BOOTSTRAP-APP.md)).

Behind Cloudflare or a load balancer, also add the proxy IPs in `cluster.yaml`:

```yaml
envoyGateway:
  trustedProxies: [173.245.48.0/20, ...]
```

- Cloudflare DNS: https://www.cloudflare.com/ips
- Cloudflare Tunnel: its dedicated pod/node CIDR (e.g. `10.42.0.0/16` on single-tenant k3s; keep narrow on multi-tenant clusters so untrusted pods cannot spoof `X-Forwarded-For`)
- Load balancer: its IPs

Still 403? Check `client_ip` in the Envoy access logs:

```bash
kubectl -n envoy-gateway logs -l app.kubernetes.io/component=proxy -c envoy | grep '"status":403'
```

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh | bash -s uninstall
```

Removes, through ArgoCD, everything kinops created: the components, the namespaces it created (label `kinops.dev/managed=true`) and their volumes (data lost), ArgoCD, then `~/kinops` (your clone).

It lists what goes away and asks first (`KSTACK_YES=1`: no question). Changes not pushed to your fork: asked again.

Kept: CRDs and your own namespaces.

Install stops if a component's namespace already exists and is not kinops'.

## License

Apache-2.0. Open source components keep their own licenses.
