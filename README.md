# Tailscale Kubernetes operator with a certificate from your own PKI

An unofficial build of the [Tailscale Kubernetes operator](https://tailscale.com/kb/1236/kubernetes-operator)
whose **API server proxy can serve a TLS certificate from a Kubernetes Secret**
instead of the Let's Encrypt certificate for the operator's `*.ts.net` name.

It is the upstream release plus [one small patch](patches/). Not affiliated
with or supported by Tailscale.

## Why

The operator's API server proxy (`kubectl` over the tailnet) serves a Let's
Encrypt certificate for the operator's MagicDNS name. Tailscale can only issue
that certificate while MagicDNS and HTTPS are enabled for the tailnet.

If you keep MagicDNS switched off:

- **up to v1.94** the proxy kept serving its cached certificate and broke only
  when it expired, about every 90 days, until MagicDNS was switched on for a
  moment;
- **from v1.96** the proxy refuses every TLS handshake with `your Tailscale
  account does not support getting TLS certs`, because tailscaled now checks
  the tailnet's HTTPS setting before it looks at the cached certificate.

With this build the proxy needs neither MagicDNS nor HTTPS on the tailnet.

## How it works

Set `TS_APISERVER_PROXY_TLS_SECRET` to the name of a `kubernetes.io/tls`
Secret in the operator's namespace. The proxy then serves that certificate:

| Client asks for | Proxy serves |
| --- | --- |
| no server name (dials the IP), or a name on the Secret's certificate | the Secret's certificate |
| another name, such as the `*.ts.net` name | the Tailscale certificate if tailscaled can provide one, otherwise the Secret's certificate |

The Secret is re-read at most once a minute, so a renewed certificate is
picked up without a restart. If the Secret is missing or broken, a certificate
read earlier stays in use until it expires, and the operator does not crash:
the problem is logged and handshakes fail until the Secret is usable.

Without the variable the operator behaves exactly like upstream.

Only the proxy that runs inside the operator (`apiServerProxyConfig.mode`) is
covered. `ProxyGroup`s of type `kube-apiserver` and Tailscale `Ingress`
resources still use Tailscale's certificates.

## Use it

1. **Issue a certificate** into the operator's namespace, for example with
   cert-manager: [deploy/certificate.yaml](deploy/certificate.yaml).

   The name on it does not have to resolve to the proxy, because `kubectl` can
   dial the tailnet IP and name the certificate separately (step 3). So an
   ACME CA can validate the name over HTTP-01 against a normal ingress; no
   DNS-01 setup is needed.

2. **Run the patched image** with the upstream Helm chart:
   [deploy/helmrelease.yaml](deploy/helmrelease.yaml). In Helm values:

   ```yaml
   operatorConfig:
     image:
       repository: ghcr.io/hm-edu/tailscale-k8s   # leave the tag unset
     extraEnv:
       - name: TS_APISERVER_PROXY_TLS_SECRET
         value: apiserver-proxy-tls
   apiServerProxyConfig:
     mode: "true"
   ```

   The operator log then shows which certificate is served:

   ```
   TLS Secret "apiserver-proxy-tls": serving certificate for k8s.example.org, issued by "...", valid until ...
   ```

3. **Point kubectl at it:**

   ```yaml
   clusters:
     - name: my-cluster
       cluster:
         server: https://100.64.0.7            # the operator's tailnet IP
         tls-server-name: k8s.example.org      # a name on the certificate
         # certificate-authority-data: ...     # only for a private CA
   users:
     - name: tailscale-auth
       user:
         token: unused
   ```

   If your DNS resolves the certificate's name to the tailnet IP, use
   `server: https://k8s.example.org` and drop `tls-server-name`.

## Images and updates

Images are published as `ghcr.io/hm-edu/tailscale-k8s:<upstream tag>`, for
`linux/amd64` and `linux/arm64`, with the same tag as the upstream release
they are built from (for example `v1.106.5`). That is also the Helm chart's `appVersion`,
which the chart uses as the default image tag, so **the chart version selects
the matching patched image** and you only ever change one number.

A [daily workflow](.github/workflows/build.yml) looks for new stable upstream
releases and, for each one without an image, applies the patch, runs the
patched package's tests and publishes the image. Nothing has to be committed
here for a new upstream release.

If upstream changed the code around the patch, the build merges the patch
from the release it was made for, and nobody has to do anything. If upstream
changed the same lines, or the patch's tests fail, no image is published and
the workflow opens an issue. To fix it:

```sh
hack/patch.sh checkout <new tag>   # upstream with the patch in ./upstream; resolve the conflicts there
hack/patch.sh test
hack/patch.sh save                 # writes the patch back to patches/
```

Pushing the changed patch to `main` rebuilds the newest releases.
[AGENTS.md](AGENTS.md) has the full procedure and the background a change
has to respect.

### Letting Copilot fix a failed build

The issue the workflow opens is written as a task for a coding agent, and
[AGENTS.md](AGENTS.md) tells the agent how to rebase the patch. So GitHub
Copilot can propose the fix: assign the issue to Copilot.

Copilot then opens a draft pull request and a person finishes it:
approve the workflow run on the pull request (GitHub does not run workflows
on Copilot's pull requests by itself), review the change, and merge. The
patch decides which certificate protects access to the cluster API, so it
should not be merged unread.

[Renovate](renovate.json) keeps the repository itself current, on top of the
[hm-edu presets](https://github.com/hm-edu/renovate-config). For each new
stable upstream release it opens a pull request that raises the default
version in the `Dockerfile` and the example chart version; the pull request's
build shows whether the patch still applies and passes its tests on that
release. GitHub Actions and the build image are pinned to digests and updated
the same way. Minor, patch and digest updates merge on their own once the
`ci` check is green; merging one that touches the build rebuilds the newest
images, which also refreshes their base image.

To update a cluster, raise the chart version once the image tag exists. If a
bot does it for you, have it wait a few days after an upstream release (in
Renovate: `minimumReleaseAge`), so the image is there first; otherwise the
operator Pod cannot pull its image and the proxy is down until it can.

## Build locally

```sh
docker build -t k8s-operator .                                   # newest stable release
docker build --build-arg TS_VERSION=v1.106.5 -t k8s-operator .   # a specific one
```

The build mirrors upstream's `build_docker.sh`: upstream's pinned Go
toolchain, build tags, version stamps and base image.

## License

BSD 3-Clause, like Tailscale; see [LICENSE](LICENSE). Tailscale is a
trademark of Tailscale Inc.
