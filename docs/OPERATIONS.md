# Operate your install

## Install from a clone

From a clone of your fork with `yq` v4 on your `PATH`:

```bash
./install.sh
```

Use `./install.sh configure` to change your answers.

The installer stops if a component namespace already exists and is not managed by kinops.

## Private fork

Use a token that can clone and push to your fork.

| Host | Token | Permissions |
|---|---|---|
| GitHub | Fine-grained personal access token | Contents: Read and write |
| GitLab | Personal or project access token | `read_repository`, `write_repository` |

Argo CD uses the same token. Grant it read access to any private app repos under the same owner that Argo CD should deploy (GitHub: Contents: Read).

```bash
export GIT_USERNAME='your-user'
export GIT_TOKEN='your-token'
curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh | bash
```

## Platform access

Argo CD, Grafana, and Infisical return HTTP 403 by default.

Add your IP to [`cluster.yaml`](../cluster.yaml), then commit and push:

```yaml
global:
  platformAccess:
    allowedIPs: [203.0.113.7/32]
```

Behind a proxy, also set its IPs or CIDRs:

```yaml
traefik:
  ports:
    websecure:
      forwardedHeaders:
        trustedIPs: [173.245.48.0/20] # Example Cloudflare range; include all relevant ranges.
```

- Cloudflare DNS: use the [Cloudflare IP ranges](https://www.cloudflare.com/ips).
- Cloudflare Tunnel: use the pod CIDR (`10.42.0.0/16` by default on k3s).
- Load balancer: use its IPs.

Still getting a 403? The client IP is the first field:

```bash
kubectl -n traefik logs deploy/traefik | grep '" 403 '
```

## Uninstall

Uninstall removes Argo CD and managed components and namespaces, including their volumes and data.

It keeps CRDs, Cilium, and namespaces kinops did not create.

The installer lists what it will remove and asks for confirmation (`KSTACK_YES=1` skips the prompts).

### Demo

```bash
curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh | bash -s uninstall
```

This also deletes the demo files (`~/kinops-try` by default).

### Install from a fork

```bash
curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh | bash -s uninstall
```

This also removes the installer directory (`~/kinops` by default). Unpushed changes in the clone trigger a separate confirmation.
