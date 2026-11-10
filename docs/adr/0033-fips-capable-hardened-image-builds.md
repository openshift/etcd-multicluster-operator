# ADR-0033: FIPS-capable operator builds on Red Hat Hardened Images

- **Status:** Accepted
- **Date:** 2026-11-10
- **Work item:** #14
- **Related:** [ADR-0003](0003-mandatory-etcd-mtls-boundary.md) (the mTLS
  boundary the crypto posture has to protect), [ADR-0015](0015-cert-manager-hub-pki.md)
  (hub PKI), [ADR-0023](0023-harness-failure-enforcement.md) (gates
  enforce, they do not advise)

## Context

The v2 architecture targets FedRAMP Moderate, so FIPS 140-3 is the build
baseline for both operators from here forward — not a flag flipped at
deploy time. Both operator images were built on the kubebuilder scaffold
defaults: `golang:1.26` as builder, `gcr.io/distroless/static:nonroot` as
runtime, and `CGO_ENABLED=0`.

That combination cannot be FIPS-capable at all. A static binary has no
libc, so it cannot link a validated cryptographic module, and Go's default
`crypto` implementation is not a validated module. The image gate (#16)
carried a documented exception for exactly these two references, owned by
this work item, so the gate would fail the moment the exception was
retired without the swap actually landing.

## Decision

### Images

| Stage | Image | Why |
|---|---|---|
| Builder | `registry.access.redhat.com/hi/go:1.26-fips-builder` | Red Hat built and published; carries Go 1.26.10 with the certified FIPS 140-3 module, `CGO_ENABLED=1`, and gcc |
| Runtime | `registry.access.redhat.com/hi/core-runtime:2-openssl-fips` | glibc plus the validated OpenSSL FIPS provider (`ossl-modules/fips.so`), nonroot user 65532 |

`hi/static` is rejected for now: it has no libc and no OpenSSL, so it can
only host fully static binaries — the one shape that cannot use a
validated module.

Both images are referenced **by tag, not by digest**. The point of the
Hardened Images stream is to flow forward: a rebuild picks up the current
1.26.x builder and 2.x runtime with their security fixes. The provenance
that matters is written into the deliverable, not into the Dockerfile —
`org.opencontainers.image.version`, `...revision` and `vcs-ref` labels on
the resulting image, the `go env` line in the build log, and the
SBOM/signature attestations published alongside each tag. Both
`BASE_IMAGE` and `RUNTIME_IMAGE` remain overridable build arguments, so a
reproducing build can pin a digest without changing the file.

### Which FIPS mechanism: the Go module, not the OpenSSL bridge

Two mechanisms were available:

1. **Go Cryptographic Module** — `GOFIPS140=certified` compiles the
   certified module in, and `GODEBUG=fips140=on` turns the mode on.
2. **OpenSSL-backed crypto** — RHEL Go's `strictfipsruntime` build tag
   routes `crypto` through the platform's validated OpenSSL.

The decision is **(1), the Go module**, because it is what the chosen
builder actually provides: `strictfipsruntime` is a downstream patch in
RHEL's Go packages, not in the upstream toolchain the Hardened Image
ships. Verified in the image, not assumed: `go env GOFIPS140` is
`certified`, `CGO_ENABLED=1`, and a binary built there reports
`crypto/fips140.Version() == v1.0.0` with `Enabled() == true`.

The Dockerfile therefore pins `GOFIPS140=certified` explicitly rather
than inheriting it, so a change in the base image's defaults cannot
silently drop the certified module.

The runtime base still carries the validated OpenSSL FIPS provider. Today
nothing in the operators goes through OpenSSL; it is there because the
operand and future components on this boundary need a validated provider
available in the image they run on (#16).

### Dynamic, not static

`CGO_ENABLED=1` is a requirement of the module, so the build is dynamic:
the binary links the runtime image's glibc. That is a deliberate reversal
of the scaffold's `CGO_ENABLED=0`, and it is the reason the runtime base
had to change at the same time.

### Runtime mode is reported and enforced

Compiling the module in does not by itself mean the process runs in FIPS
mode: `GODEBUG` in a pod's environment can turn it off, and a silently
non-compliant operator is worse than one that refuses to start. Three
layers, in order of authority:

1. `//go:debug fips140=on` at the top of each `cmd/main.go` — the binary
   defaults to FIPS mode regardless of the environment it lands in.
2. `ENV GODEBUG=fips140=on` in the runtime image — visible to anyone
   inspecting the pod, and the value the build was tested with.
3. `--require-fips=true` (the default, and set explicitly in
   `config/manager/manager.yaml`) — startup logs
   `FIPS 140-3 mode {"enabled":…, "required":…, "module":"v1.0.0"}` and
   exits non-zero when the mode is required but inactive.

### TLS needs no hand-maintained cipher list

With `fips140=on`, `crypto/tls` filters its own defaults to the algorithms
tested as part of the module
(`crypto/tls/defaults_fips140.go`, applied for `fips140` in `on` or
`only`): TLS 1.2 and 1.3 only; AES-GCM and AES-CBC-SHA256 ECDHE suites;
no ChaCha20-Poly1305, no SHA-1, 3DES or RC4, no RSA PKCS #1 v1.5 key
transport, no TLS 1.0/1.1; hybrid ML-KEM plus P-256/P-384/P-521 curves;
peer certificates limited to RSA ≥ 2048, ECDSA P-256/384/521 or Ed25519.
The mode is the whitelist — the operators must not declare their own
cipher suites or curve preferences, which would only be intersected with
these and would drift.

### Multi-architecture builds under emulation

`CGO_ENABLED=1` breaks the harness's old cross-compile trick (pointing the
builder stage at `BUILDPLATFORM` and letting Go emit the other
architecture) because the builder has no aarch64 cross toolchain. The
fleet builds each platform in its own architecture under qemu instead:
amd64 native, arm64 emulated, both legs into one manifest list.
`harness/aws/registry.sh` fails fast when `qemu-aarch64` binfmt is not
registered rather than producing an amd64 binary inside an arm64 image.

## Consequences

- Both operator images are FIPS-capable and are the only operator image
  shape from here forward; the #16 image-gate exceptions for the operator
  Dockerfiles, their Makefiles and the fleet build script are retired, so a
  regression to a `gcr.io`/`docker.io` base fails the gate.
- The gate is empirical, not declarative: `harness/fips-check.sh` reads
  each running operator's own startup line. It runs in the kind chain
  (`make fips-check`, before the suites) and in the AWS fleet's
  `deploy.sh operators` step.
- The runtime base is a glibc image with a shell, where the old base had
  none. The compensating controls are the nonroot user (65532, unchanged),
  no shell in any container command, and the operator's existing RBAC
  scope; the surface delta is accepted in exchange for a validated crypto
  provider being present in the image.
- arm64 image builds are minutes slower (emulation) and require binfmt on
  whichever host runs `registry.sh`.
- The **operand** (etcd) is not covered here: it is #16's scope, and
  OpenShift's etcd is already built with `X:strictfipsruntime`. A FIPS
  posture on FIPS-enabled OpenShift *nodes* — kernel mode, host
  attestation — is #9's proof, not this ADR's. Here, "FIPS-capable" is a
  claim about the userspace operator binaries and the algorithms they
  will use.
- Tag-based pinning trades byte-identical rebuilds for currency with
  security fixes. A reproducibility requirement is met by overriding
  `BASE_IMAGE`/`RUNTIME_IMAGE` with digests, not by changing the default.
