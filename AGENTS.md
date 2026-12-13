# AGENTS.md

Instructions for coding agents working in this repository. People new to it
can read it the same way. [README.md](README.md) is the user-facing
description; this file is about changing the repository.

## What this repository is

It publishes an unofficial image of the Tailscale Kubernetes operator: an
upstream release plus **one patch**. It is not a fork. The repository holds
only the patch, the build and the automation around it. Upstream's source is
cloned at build time and is never committed here.

| Path | What it is |
| --- | --- |
| `patches/0001-…patch` | The patch. Written by `hack/patch.sh save`, never by hand. |
| `hack/patch.sh` | Applies, tests and regenerates the patch against an upstream release. |
| `Dockerfile` | Clones an upstream tag, applies the patch, runs its tests, builds the operator the way upstream's `build_docker.sh` does. |
| `.github/workflows/build.yml` | Builds and publishes images; opens an issue when a scheduled build fails. |
| `renovate.json` | Renovate configuration, on top of the `hm-edu/renovate-config` presets. |
| `deploy/` | Example manifests with placeholder names. Not a deployment of anything. |

## Background

The operator's API server proxy lets `kubectl` reach a cluster over the
tailnet. It terminates TLS itself and gets its certificate from tailscaled
(`ap.lc.GetCertificate` in `k8s-operator/api-proxy/proxy.go`). That is a Let's
Encrypt certificate for the operator's `*.ts.net` name, which Tailscale issues
only while MagicDNS and HTTPS are enabled for the tailnet.

The people this image is for keep MagicDNS off, because it interferes with
split DNS on their clients. For them:

- up to v1.94 the proxy kept serving its cached certificate until it expired;
- from v1.96.0 (upstream commit `5edfa6f9a`, wildcard certificate support)
  tailscaled checks the tailnet's certificate domains before it looks at the
  cache (`resolveCertDomain`, in `feature/acme/cert.go` as of v1.106), so
  every TLS handshake fails with `your Tailscale account does not support
  getting TLS certs`.

So the proxy is unusable on current releases without MagicDNS. The patch lets
it serve a certificate from a `kubernetes.io/tls` Secret instead, issued by
whatever CA the cluster's operators use.

Decisions behind the patch, which a change has to respect:

- **The certificate comes from a Secret read over the Kubernetes API, not
  from a mounted file.** The upstream Helm chart cannot add volumes to the
  operator, and the operator's Role may already read Secrets in its own
  namespace. This way the upstream chart is used unchanged.
- **It is opt-in.** Without `TS_APISERVER_PROXY_TLS_SECRET` the operator
  behaves exactly like upstream.
- **A certificate problem never takes the operator down.** The operator does
  much more than run this proxy.
- **The image tag is the upstream tag** (`v1.106.5`), which is also the Helm
  chart's `appVersion`. The chart version therefore selects the matching
  image. Do not add suffixes or other tag schemes.

## What the patch must keep doing

The patch adds `tlssecret.go` and `tlssecret_test.go` to
`k8s-operator/api-proxy/` and one hook in `Run()` in `proxy.go`, where the
proxy builds its `tls.Config`. Each line below has a test in
`tlssecret_test.go`.

- With the variable unset, `GetCertificate` is upstream's.
- The Secret's certificate is served when the client sends no server name or
  a name the certificate covers.
- For another name, upstream's certificate is served if tailscaled can
  provide one; otherwise the Secret's certificate.
- The Secret is re-read at most once a minute, and a renewed certificate is
  picked up without a restart.
- If the Secret goes missing or becomes invalid, a certificate read earlier
  stays in use until it expires.
- A certificate that is already expired at the first read is not served.
- No failure to read or parse the Secret crashes or blocks the operator. It
  is logged, once per distinct problem.

## Rules

- Keep the patch inside `k8s-operator/api-proxy/`: its own files plus the one
  hook. The smaller the hook, the less often upstream changes conflict with
  it. Do not refactor upstream code in the patch and do not change `go.mod`.
- Do not delete or weaken a test to make a build pass. Adapting a test to an
  upstream API it uses is fine; say so in the pull request.
- Do not edit the patch file by hand and do not commit `upstream/`.
- This repository is public. No internal hostnames, IP addresses, tailnet
  names, organisation-specific URLs or credentials, anywhere, including
  commit messages and pull requests. Examples use `example.org` and
  `100.64.0.x`.
- Do not raise pinned versions or digests by hand (actions, base images,
  `TS_VERSION`, the example chart version). Renovate does that.
  `MIN_VERSION` in the workflow is the exception, see below.
- Commit messages follow Conventional Commits (`fix: …`, `chore: …`).

## Working on the patch

```sh
hack/patch.sh checkout v1.106.5   # upstream at that tag, with the patch, in ./upstream
# edit files under upstream/k8s-operator/api-proxy/
hack/patch.sh test                # go vet, go test, compile the operator
hack/patch.sh save                # write upstream/'s changes back to patches/
```

`checkout` first tries to apply the patch as it is. If upstream changed the
code around it, it merges: the patch's changes since its base release (the
`Base:` line in the patch) are combined with upstream's changes since then.
Lines changed by both become conflicts, marked with `<<<<<<<` in the files,
and the command exits non-zero. The image build does the same, except that a
conflict fails the build.

`save` stages everything in `upstream/` and writes it out, and prints the
list of changed files. Check that list: only the three files of the patch
belong in it.

`hack/patch.sh verify <tag>...` checks the saved patch on one or more
releases in fresh clones, the way the image build does.

The first run downloads upstream's Go toolchain and modules and takes a few
minutes. Nothing needs to be installed besides `git`, `bash` and `curl`.

## How releases get built

- A daily workflow builds every stable upstream release that has no image
  yet. Stable releases have an even minor version (`v1.106.x`, not
  `v1.107.x`). Nothing has to be committed here for a new release.
- A push to `main` that touches the patch, `hack/`, the `Dockerfile` or the
  workflow rebuilds the newest `KEEP` stable releases from `MIN_VERSION` on
  (both in `build.yml`). A pull request builds only the newest one, without
  publishing.
- Renovate opens a pull request per upstream release that raises
  `TS_VERSION` in the `Dockerfile` and the chart version in `deploy/`, and
  merges it when the `ci` check is green.

To list the releases a push to `main` would rebuild (three by default; drop
those older than `MIN_VERSION`):

```sh
git ls-remote --tags --refs https://github.com/tailscale/tailscale 'v1.*' \
  | sed 's#.*refs/tags/##' | grep -Ex 'v1\.[0-9]*[02468]\.[0-9]+' | sort -V | tail -n 3
```

## When a build fails

A failed scheduled build opens the issue "Scheduled build failed" with a link
to the run. Work through it in this order.

1. **Find the cause.** Read the failed step in the run's log, or reproduce it
   with `hack/patch.sh verify <tag>`.

   | What failed | Cause | What to do |
   | --- | --- | --- |
   | `patch.sh apply`, with "the patch conflicts with this release" | Upstream changed the lines the patch changes. | Steps 2 to 6. |
   | `go test`, or compiling the operator, in a file of the patch or in `proxy.go` | Upstream changed something the patch uses. | Steps 2 to 6. |
   | Anything else: network, registry, picking versions, looking up the base image, upstream's own code not compiling | Not the patch. | Leave the patch alone. Say in the issue what failed. Fix the `Dockerfile` or workflow only if the defect is in them. |

2. **Check out the release:** `hack/patch.sh checkout <tag>`. Resolve the
   conflicts in `upstream/`, or fix what no longer compiles or passes. Read
   what upstream changed and why before choosing a resolution; the aim is the
   behaviour listed under "What the patch must keep doing", on top of
   upstream's new code.

3. **Test:** `hack/patch.sh test`.

4. **Save:** `hack/patch.sh save`.

5. **Check the older releases that are still built:** list them (command
   above) and run `hack/patch.sh verify` on them. If the new patch does not
   work on an older one, set `MIN_VERSION` in
   `.github/workflows/build.yml` to the oldest release it does work on.
   Images that already exist for older releases stay published. If you
   cannot change workflow files, say in the pull request which value
   `MIN_VERSION` needs.

6. **Open a pull request** titled `fix: rebase patch onto <tag>` that closes
   the issue. Say what upstream changed, how the patch was adapted, and
   whether anything under "What the patch must keep doing" behaves
   differently now. A person reviews and merges it; merging publishes the
   images.

Stop and describe the situation in the issue, instead of forcing a fix, when:

- upstream removed or redesigned the in-process API server proxy, or the way
  it obtains its certificate, so that there is no place left for an
  equivalent hook;
- upstream gained its own way to serve a custom certificate, or serves the
  cached certificate without MagicDNS again. The patch may then be obsolete,
  which is for the maintainers to decide;
- a fix would need changes outside `k8s-operator/api-proxy/`, or a weaker
  test.

## Before opening any pull request

- Patch changed: `hack/patch.sh test` passed and the patch was written by
  `hack/patch.sh save`.
- Workflow changed: `actionlint` passes.
- `renovate.json` changed:
  `npx --yes --package renovate -- renovate-config-validator --strict renovate.json` passes.
- `Dockerfile` or `hack/patch.sh` changed: `docker build .` succeeds, if
  Docker is available. The pull request's `ci` check runs it in any case.
