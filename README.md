# kinops Community

## What is kinops Community?

**kinops Community** is a free, open source GitOps platform for Kubernetes.

The installer bootstraps Argo CD, which deploys the platform components and your apps.

## What isn't kinops Community?

It does not create a Kubernetes cluster. It installs on one you already have.

## Why kinops Community?

Manage your platform and apps from Git. Push a change and Argo CD syncs it to the cluster.

## Documentation

- [kinops docs](https://shop.kien.cc/docs) — install and configuration guides.
- [Architecture](docs/ARCHITECTURE.md) — how the repo and Argo CD fit together.
- [Deploy your app](docs/BOOTSTRAP-APP.md) — from your fork or a separate repo.
- [Operate your install](docs/OPERATIONS.md) — private forks, platform access, and uninstall.

## Quick start

### Requirements

A Kubernetes cluster with cluster-admin access in your current `kubectl` context, plus `kubectl`, `helm`, and `git`.

See the [install requirements](https://shop.kien.cc/docs/install#requirements) for sizing and tool details.

### Try it

Run a demo on your cluster without a fork.

```bash
curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/try.sh | bash
```

### Install from your fork

[Fork this repo](https://github.com/kinopshq/core/fork), then run the installer.

On first run, it configures your fork and pushes the settings before installing.

```bash
curl -fsSL https://raw.githubusercontent.com/kinopshq/core/main/scripts/install.sh | bash
```

## License

[Apache 2.0](LICENSE). Components keep their own licenses.
