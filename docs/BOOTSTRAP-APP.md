# Bootstrap your app

Your app is a Helm chart in `helm/apps/<name>/`. Push it to Git: ArgoCD deploys it.

## Quick start

Copy an example, rename it, set your image:

```bash
cp -r examples/app-template/backend helm/apps/my-app
$EDITOR helm/apps/my-app/Chart.yaml helm/apps/my-app/values.yaml   # name, image, port, host
```

Commit and push:

```bash
git add helm/apps/my-app
git commit -m "feat: add my-app"
git push
```

ArgoCD picks up the new folder and creates the `my-app` application.

From your fork, `./install.sh first-app` can also create, push, and deploy the app. The installer offers this at the end of setup.

## Check it in ArgoCD

- UI: `https://argocd.<your-domain>`, app `my-app` must be *Synced* and *Healthy*.
- CLI:

  ```bash
  kubectl -n argocd get applications
  kubectl -n my-app get pods
  ```

## Restrict it to some IPs (optional)

Your app is open to everyone by default.

To use the same [IP allowlist as the platform UIs](OPERATIONS.md#platform-access):

1. Copy `helm/platform/monitoring/templates/platform-access.yaml` to `helm/apps/my-app/templates/`.
2. Add this filter to your route rule (`route.main.rules[]` in values.yaml):

   ```yaml
   filters:
     - type: ExtensionRef
       extensionRef: {group: traefik.io, kind: Middleware, name: platform-access}
   ```

## Examples

In [`examples/`](../examples/):

- `app-template/`: one folder per workload kind (backend, frontend, worker, job, cronjob, statefulset, daemonset).
- `postgres-api/`: an API with its own PostgreSQL database.

## Deploy from a separate repo

Create an AppProject and an ApplicationSet in `argocd/applications/apps/my-apps/`.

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

Add both to [`argocd/applications/apps/kustomization.yaml`](../argocd/applications/apps/kustomization.yaml):

```yaml
resources:
  - app-project.yaml
  - appset.yaml
  - my-apps/app-project.yaml
  - my-apps/appset.yaml
```

Commit and push the changes to your kinops fork.
