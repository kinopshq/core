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

## Check it in ArgoCD

- UI: `https://argocd.<your-domain>`, app `my-app` must be *Synced* and *Healthy*.
- CLI:

  ```bash
  kubectl -n argocd get applications
  kubectl -n my-app get pods
  ```

## Trusted IPs and public apps

Every HTTPS listener on the Gateway only answers IPs listed in `/trusted-ips.yaml` by default (empty = HTTP 403). Your app inherits this automatically without needing its own `SecurityPolicy`.

To expose a specific app publicly (bypassing the Gateway default for that route), add a `SecurityPolicy` targeting its `HTTPRoute` in `helm/apps/my-app/templates/public-access.yaml`:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: public-access
  namespace: {{ .Release.Namespace }}
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: my-app
  authorization:
    defaultAction: Allow
```

## Examples

In [`examples/`](../examples/):

- `app-template/`: one folder per workload kind (backend, frontend, worker, job, cronjob, statefulset, daemonset).
- `postgres-api/`: an API with its own PostgreSQL database.
