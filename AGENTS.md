# Drycc Registry — Agent Instructions

> Component of the Drycc Workflow platform. `../workflow/AGENTS.md` defines
> the platform-wide rules — Language, commit format, design and test
> discipline, the Controller API contract, CI-injected build variables
> (DEV_REGISTRY/CODENAME), and the integration architecture — and they
> apply in full here. This file adds only the rules specific to this
> repository; update it in the same commit that changes them.

## Project

Container registry component: a distribution-based Container registry
for use in Kubernetes, plus a proxy deployed on every worker node so
node daemons reach the registry over localhost without
`--insecure-registry`. Ships the Go server, `rootfs/`, and
`charts/registry`.

## Build and Test

- `make build` — compile the Go binary in the go-dev image
- `make test` — `test-style` plus the containerized functional suite
- `make test-chart` — chart tests
- `make test-e2e`, `make test-e2e-extended` — kind-based suites
- `make podman-build podman-push` — build and push the image
