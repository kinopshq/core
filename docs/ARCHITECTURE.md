# Architecture

One Git repo describes the whole cluster. You edit files and push, ArgoCD deploys them.

## Layout

```text
argocd/            declares the platform ApplicationSets (everything ArgoCD deploys for the platform)
helm/platform/     platform components: one chart + values per component
helm/apps/         your apps, one folder per app
examples/          app charts to copy into helm/apps/
scripts/           one-line install / try scripts
hack/              repo checks (validate, network policies)
docs/              guides
cluster.yaml       your cluster settings (domain, options)
trusted-ips.yaml   IPs/CIDRs allowed to reach HTTPS routes on the Gateway
install.sh         bootstrap: doctor, install
```

## How it flows

- `install.sh` installs ArgoCD and applies `argocd/app-of-apps.yaml`.
- The app-of-apps creates the ApplicationSets in `argocd/applications/`.
- The ApplicationSets deploy every chart in `helm/platform/` and `helm/apps/`.
- You push to Git, ArgoCD syncs.

## argocd/

```text
argocd/
  app-of-apps.yaml               root app: the repo/branch ArgoCD follows
  applications/
    platform/appset.yaml         one Application per platform component
    platform/app-project.yaml    ArgoCD project of the components
    apps/appset.yaml             one Application per folder in helm/apps/
    apps/app-project.yaml        ArgoCD project of your apps
```

Enabled components: argocd, envoy-gateway, cert-manager, external-secrets, openebs, cloudnative-pg, infisical, reloader, metrics-server, radar.

Off by default: cilium, external-dns.

The component list lives in `argocd/applications/platform/appset.yaml`:

```yaml
generators:
  - list:
      elements:
        - app: envoy-gateway      # folder helm/platform/envoy-gateway
          namespace: envoy-gateway # namespace it is deployed in
        # - app: external-dns     # commented = disabled
        #   namespace: external-dns
```

- **Disable a component:** comment out its entry, push. ArgoCD removes it.
- **Enable a component:** uncomment its entry, push.
- **Add a component:** create `helm/platform/<app>/` (see below), add `- app: <app>` + `namespace:` to the list, push.

## helm/platform/

Each component wraps an upstream chart:

```text
helm/platform/envoy-gateway/
  Chart.yaml     upstream chart + version
  values.yaml    our settings for it
```

```yaml
# Chart.yaml
dependencies:
  - name: gateway-helm
    repository: oci://docker.io/envoyproxy
    version: v1.10.1
```

- **Change settings:** edit `values.yaml` (keys go under the wrapper key like `envoyGateway:` or the dependency name like `gateway-helm:`), push.
- **Bump the upstream chart:** change `version` in `Chart.yaml`, push.
- **Cluster-wide settings** (domain, options): `cluster.yaml`, passed to every component.
- **Trusted IPs**: `trusted-ips.yaml`, passed to every component and enforced centrally on HTTPS Gateway listeners by `helm/platform/envoy-gateway/templates/security-policy.yaml` (override per public app with an `HTTPRoute` `SecurityPolicy` using `defaultAction: Allow`).

## helm/apps/

Your apps. One folder = one Helm chart = one ArgoCD app, picked up automatically.

```bash
cp -r examples/postgres-api helm/apps/my-app
git add helm/apps/my-app && git commit -m "feat: add my-app" && git push
```

Full guide: [BOOTSTRAP-APP.md](BOOTSTRAP-APP.md).
