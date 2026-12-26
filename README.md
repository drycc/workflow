# Drycc workflow
[![Build Status](https://woodpecker.drycc.dev/api/badges/drycc/workflow/status.svg)](https://woodpecker.drycc.dev/drycc/workflow)

**Drycc Workflow** is an open source Container as a Service (CaaS) that adds a developer-friendly layer to any [Kubernetes](http://kubernetes.io) cluster, making it easy to deploy and manage applications.

To **get started** with **Drycc Workflow** please read the [Quick Start Guide](https://www.drycc.dev/docs/quickstart/).

Visit [https://www.drycc.dev](https://www.drycc.dev) for more information on [why you should use Drycc Workflow](https://www.drycc.dev/docs/understanding-workflow/concepts/) or [learn about its features](https://www.drycc.dev/docs/understanding-workflow/architecture/).

This repository contains the source code for Drycc Workflow documentation. If you're looking for individual components, they live in their own repositories.

Please see below for links and descriptions of each component:

- [gateway](https://github.com/drycc/gateway) - Workflow gateway charts
- [passport](https://github.com/drycc/passport) - Workflow single sign on system
- [controller](https://github.com/drycc/controller) - Workflow API server
- [builder](https://github.com/drycc/builder) - Git server and source-to-image component
- [imagebuilder](https://github.com/drycc/imagebuilder) - The builder for Container Image and [CNCF Buildpacks](https://buildpacks.io/) based applications
- [fluentbit](https://github.com/drycc/fluentbit) - Backend log shipping mechanism for `drycc logs`
- [database](https://github.com/drycc/database) - Central database based on PostgreSQL
- [registry](https://github.com/drycc/registry) - The Container registry
- [grafana](https://github.com/drycc/grafana) - Central monitor grafana
- [victoriametrics](https://github.com/drycc/victoriametrics) - The monitor database
- [storage](https://github.com/drycc/storage) - The in-cluster, kubernetes storage, s3 api compatible, hybrid storage system.
- [workflow-cli](https://github.com/drycc/workflow-cli) - Workflow CLI `drycc`

## Addon installation

The Addon charts are installed independently of the Workflow umbrella release.
With `helm`, `kubectl`, and a cluster configuration available, install the
reference Helm provider from a Workflow source checkout:

```bash
./install-addons.sh --providers helm --values addons/values/quickstart.yaml
```

`addons/values/production.example.yaml` is the production values baseline. The
values file configures the runtime release; `addons/versions.env` pins every
chart to an exact version. `ADDONS_CHARTS_URL` selects the OCI channel root and
defaults to `oci://registry.drycc.dev/drycc-addons/charts`. Use
`ADDONS_VERSIONS_FILE` only to select another complete matrix of exact versions,
such as the mutable `1.0.0` testing packages.

Installation is strictly ordered: runtime; Crossplane, shared function, and all
upstream Provider health; API; then each requested provider catalog. The Helm
catalog is installed with `addon=""`; native catalogs receive no instance
dispatch values. The `aws` and `aliyun` names are reserved for their native
catalogs and fail before any change until their exact chart versions are added
to the matrix. The installer creates no Addon XRs, deletes no resources, and
performs no cloud operations. Create Addon instances through Controller after
installation.

For an isolated kind registry that serves OCI over plaintext HTTP, select both
its channel root and the explicit plain-HTTP option:

```bash
ADDONS_CHARTS_URL=oci://127.0.0.1:5555/drycc-addons/charts-testing \
ADDONS_PLAIN_HTTP=1 \
  ./install-addons.sh --providers helm --values addons/values/quickstart.yaml
```

Do not enable `ADDONS_PLAIN_HTTP` outside an isolated test registry. Chart
publication and the release version-matrix rules are in
[the release runbook](docs/release.md).

We welcome your input! If you have feedback, please [submit an issue](https://github.com/drycc/workflow/issues). 
If you'd like to participate in development, please [submit a pull request](https://github.com/drycc/workflow/pulls).
