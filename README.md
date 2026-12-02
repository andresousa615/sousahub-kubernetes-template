# sousahub

A single-node Kubernetes (k3s) server I run at home on a 2016 laptop. It hosts my media server, the automation
behind my website's contact form, and the three backend services of a small software product I sell: a licence
server, a customer-facing requests app and an admin panel.

I built it to learn Kubernetes properly, by hand, with one rule: **no port is ever forwarded on the home router.**
Every way in is either an outbound tunnel or a private WireGuard network, and every workload sits in its own
namespace behind NetworkPolicies that only allow what it needs.

> This is a sanitised copy of my private repository, prepared to share with recruiters. Internal hostnames, the
> tailnet name, domains, e-mail addresses, private image references and product names have been replaced with
> placeholders (`tailnet-name.ts.net`, `example.com`, `OWNER`), and resource names were translated to English.
> The structure, security model and configuration are the ones running in production.

![Architecture: five ways in, each landing in its own namespace](docs/architecture.svg)

### The diagram in plain words

Read it left to right: **who** connects, **how** they get in, and **where** they land on the server.

- **Website visitor.** My professional website (consulting and training) is a static site on Cloudflare Pages. Its
  contact form is the only thing on the site that talks to my server: the request goes through Cloudflare, down a
  tunnel, past a small nginx "gatekeeper", into n8n, which books a call slot in my calendar and e-mails me.
- **Customer's desktop app.** I build and sell a desktop application. Each installed copy checks its licence
  against my licence server, which is the only service on the server open to the whole internet.
- **Customer's phone.** A companion web app (installable on the phone) where the same customers request documents.
  It is not public: each customer is invited onto my private Tailscale network and signs in with a passkey.
- **Me.** From my laptop or phone, over the same private network, I manage the cluster, edit the n8n workflows and
  use an admin panel that manages licences and customer accounts.
- **Devices at home.** The TV and computers at home watch films from Jellyfin over the home network.

Each of these lands in its own Kubernetes namespace with rules that say exactly who may talk to whom, so a problem
in one part cannot spread to the others. Underneath, an SSD holds the system and app state and a 1 TB disk holds the
films and service data.

## What runs on it

k3s v1.36 on Ubuntu Server 24.04, one node (the 2016 laptop: a 256 GB SSD for the system and app state, a 1 TB
HDD for files). Only the base add-ons run (CoreDNS, local-path provisioner, metrics-server): Traefik is disabled and there are no LoadBalancer Services, because nothing needs an Ingress.
Everything runs as a Kubernetes Deployment; outside the cluster the host only runs `tailscaled` (Serve and Funnel),
the nftables IPv6 filter, `unattended-upgrades` for security patches and `smartmontools` watching the disks.
I manage the cluster from my laptop over the tailnet with `kubectl` and Headlamp (a desktop app, nothing installed
in-cluster).

The tools, for readers who have not used them:

- **Jellyfin**: open-source media server (films and series), with apps for TVs and phones.
- **n8n**: self-hosted workflow automation (a node-based editor; workflows can run JavaScript in "Code" nodes).
- **Tailscale**: a mesh VPN built on WireGuard. Every device ("node") joins a private network (the *tailnet*) and
  gets a stable `100.x` address and a name under `*.ts.net`; access between nodes is set by ACLs. **Serve** publishes
  a local port as HTTPS inside the tailnet; **Funnel** publishes it to the whole internet through Tailscale's relays.
  Neither needs an open port on the router.
- **Cloudflare Tunnel** (`cloudflared`): an agent that dials out to Cloudflare and receives requests for a hostname
  over that connection. **Cloudflare Access** authenticates requests at Cloudflare's edge before they reach the tunnel.
- **Headlamp**: a Kubernetes GUI, used here as a desktop app with the same kubeconfig as `kubectl`.

| Namespace | Workload | How it is reached | What it may reach |
|---|---|---|---|
| `media` | Jellyfin | home LAN on NodePort 30096, or the tailnet | DNS, public internet |
| `n8n` | n8n + JavaScript task runner (sidecar) | public webhook only via `hooks`; editor only on the tailnet | DNS, public internet |
| `hooks` | `cloudflared` (2 replicas) + nginx "gatekeeper" | Cloudflare Access + Tunnel, dialled out | gatekeeper → n8n:5678 only |
| `licensing` | licence server (Node.js) | Tailscale Funnel → NodePort 30080 | **nothing**, not even DNS |
| `requests` | requests app + Tailscale sidecar | the tailnet only (HTTPS on its own device name) | DNS, port 443 (the external portal it fetches documents from, and Tailscale) |
| `admin-panel` | admin panel + Tailscale sidecar | the tailnet only, for my user only | DNS, 443, the two admin APIs |

## Repository layout

```
k8s/
  media/         jellyfin.yaml, jellyfin-networkpolicy.yaml
  n8n/           n8n.yaml, n8n-networkpolicy.yaml
  hooks/         hooks.yaml (tunnel + gatekeeper), hooks-networkpolicy.yaml
  licensing/     license-server.yaml, license-server-networkpolicy.yaml
  requests/      requests-service.yaml, requests-networkpolicy.yaml
  admin-panel/   admin-panel.yaml, admin-panel-networkpolicy.yaml
host/            nftables IPv6 input filter + systemd unit that applies it at boot
backup/          weekly n8n backup (launchd), restore rehearsal in Docker
n8n/workflows/   the three n8n workflows, exported without credentials
docs/            architecture diagram
```

Every manifest starts with a header comment that explains what it is for, what must exist before applying it,
and how to undo it.

## Security model

### No open ports
The router forwards nothing. The diagram shows five ways in: the four below, each landing in a single namespace,
plus my own administrative access.

1. **Website form → n8n.** The static site's Pages Function calls `hooks.example.com` with a Cloudflare Access
   service token. Cloudflare's tunnel connects *outwards* from `cloudflared`, which can only talk to the gatekeeper.
   The gatekeeper is an unprivileged nginx that returns 404 for everything except `POST /webhook/contacto`, rejects
   requests without the Access JWT header, and **drops all incoming headers** before proxying (n8n stores headers in
   its execution history, and they would contain the Access secret). n8n's own policy only accepts the gatekeeper,
   so even a misconfigured tunnel rule could never expose the n8n editor.
2. **Licence checks → licence server.** Tailscale Funnel, run by `tailscaled` on the host, publishes port 443 of
   the node and forwards it to `127.0.0.1:30080`, the server's NodePort. This is
   the only workload on the public internet, so it has **no egress at all**: if it were compromised it could not
   reach anything else, call out, or even resolve a name.
3. **Requests app and admin panel → their pods.** Each pod carries its own Tailscale container in *userspace* mode
   (no root, no `NET_ADMIN`, no tun device) that joins the tailnet as its own device and terminates HTTPS. The app
   listens on localhost only. The requests app has no Kubernetes Service for customer traffic at all. It is a PWA
   where customers ask for official documents; the service fetches them from an external web portal with headless
   Chromium (Playwright), which is why its egress allows port 443. The admin
   panel trusts the `Tailscale-User-Login` header only because nothing but its own sidecar can reach it, and then
   also requires a passkey.
4. **Home LAN → Jellyfin** on NodePort 30096. Because it is the most exposed pod at home, its egress excludes the
   LAN, the cluster range and the tailnet.

My own access (SSH, the k3s API, the n8n editor through `tailscale serve`) goes over the tailnet only.

The node also has a public IPv6 address from the ISP. `host/ipv6-filter.nft` drops new inbound TCP over IPv6
unless it arrives on `tailscale0`, so SSH, the k3s API and the kubelet are not reachable over IPv6.

### Network policies
k3s enforces NetworkPolicies out of the box. Each namespace has explicit ingress and/or egress rules; `hooks` starts
from a default-deny. Egress to "the internet" always excludes `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`,
`100.64.0.0/10` (tailnet) and `169.254.0.0/16`. Cross-namespace calls need a rule on **both** sides: the admin
panel's egress allows port 8081 of the two services, and each service's ingress allows only the admin-panel pod on
8081. The admin APIs are ClusterIP Services, so they never open a port on the node.

### Pod hardening
Applied everywhere unless the comment in the manifest says why not:

- non-root UIDs; services that own files on the host use UIDs that do not exist on the node (10001, 10002), and the
  sidecar runs as a *different* user from the app so neither can read the other's files;
- `allowPrivilegeEscalation: false`, all capabilities dropped, `seccompProfile: RuntimeDefault`;
- read-only root filesystem, with small `emptyDir` volumes for `/tmp` (in memory where secrets or sessions pass);
- `automountServiceAccountToken: false` and `enableServiceLinks: false`: nothing here talks to the Kubernetes API;
- every image pinned by digest, so a restart can never pull something new;
- secrets mounted as files with mode `0440` and passed to apps as a **path**, never as an environment variable;
- one replica and `strategy: Recreate` wherever there is SQLite or on-disk state, so there are never two writers.

### Secrets
No secret is ever written to a file in this repository (`.gitignore` also blocks the usual suspects). They are
created by command with `read -s`, for example:

```sh
read -s KEY
kubectl -n n8n create secret generic n8n-encryption-key --from-literal=N8N_ENCRYPTION_KEY="$KEY"
unset KEY
```

Each manifest's header lists the Secrets it expects. Long-lived values (the n8n encryption key, the licence signing
key) also live in a password manager; Tailscale auth keys are single-use and deleted after the first start.

## Backups and restore

`backup/n8n-backup.sh` runs from launchd on my laptop every hour, but only copies when the last good backup is a
week old, so a laptop that was off simply catches up. It exports workflows and **still-encrypted** credentials
over `kubectl exec` (nothing is written on the server), refuses to keep a backup whose credentials look decrypted,
writes checksums, keeps the last four, and raises a macOS notification on failure or when a workflow changed (the
normalised workflows in `n8n/workflows/` are then reviewed and committed by hand). Execution history is
deliberately not backed up: it holds phone numbers that the privacy policy promises to delete after 14 days.

`backup/n8n-restore-test.sh` proves a backup is usable: it checks the checksums, imports everything into a
throwaway n8n in Docker, **deactivates every workflow before it starts** (otherwise the daily clean-up would delete
real e-mails and calendar events from the copy), and shows that the key decrypts each credential by printing only
field names.

## Design decisions

| Choice | Why | Instead of |
|---|---|---|
| k3s, single node | the goal was to learn Kubernetes; k3s is built for small machines | Docker Compose, CasaOS |
| Ubuntu Server, no desktop | saves RAM; everything is managed over SSH and `kubectl` | Ubuntu Desktop |
| OS on SSD, data on HDD under `/srv` | the OS or the apps can be reinstalled without touching files | everything on one disk |
| Tailscale for my access | nothing exposed; same kubeconfig works at home and away | port forwarding (never) |
| Tailscale sidecar per app | each app gets its own device, HTTPS name and ACL tag | one shared ingress |
| Cloudflare Tunnel + Access for the form | the only public webhook, authenticated before it reaches the house | exposing n8n |
| nginx gatekeeper in front of n8n | one fixed path, headers stripped, n8n editor never reachable from the tunnel | a tunnel rule straight to n8n |
| PVCs (local-path) for app state | the standard way; on the SSD, which is fast | hostPath for everything |
| hostPath, read-only, for the media library | the files already exist on the HDD and Jellyfin must never delete them | a PVC (local-path only creates empty dirs) |
| NodePort for Jellyfin | one node, LAN and tailnet only, no domain needed | an Ingress controller |
| n8n task runner as a sidecar | Code-node JavaScript runs away from the database and credentials | in-process execution |

## n8n workflows

`n8n/workflows/` holds the three workflows behind the contact form (Portuguese content, as on the site):

- **contact-form**: webhook → validation in a Code node (honeypot field, name sanitising, phone-number rules that
  only accept countries outside the usual call-back-fraud destinations) → Google Calendar event at the next slot
  the visitor asked for → e-mail to me → JSON reply;
- **contact-cleanup**: every night at 4 a.m. deletes form e-mails and calendar events older than 14 days (GDPR);
- **error-alerts**: e-mails me when any workflow fails.

## Known limitations

- **One node.** If the laptop is off, the form, the licence checks and the requests app are down (the website itself
  stays up on Cloudflare Pages).
- **Secrets are not encrypted at rest.** k3s keeps cluster state in SQLite and `secrets-encryption` is not enabled,
  so anyone with root on the node can read them. Long-lived keys are also in a password manager.
- **The gatekeeper checks that the Access JWT header is present, not that it is valid.** Verifying its signature
  against the Cloudflare team's public keys would make that safety net real if Access were ever switched off.
- **Tailscale sidecars always use relays.** Their egress allows TCP 443 only, so WireGuard cannot go direct over
  UDP and traffic goes through Tailscale's DERP relays. It works; it adds latency.
- **The n8n editor's `tailscale serve` target is the Service's ClusterIP.** It breaks if the Service is recreated;
  a NodePort on `127.0.0.1` (as for the licence server) would be stable.
- **Only n8n has automated, tested backups.** The hostPath data under `/srv` is not backed up off-site yet.

## Using this repository

The manifests are the production ones with names replaced, so they are meant to be read rather than applied as-is.
To apply them elsewhere, replace the placeholders (`example.com`, `tailnet-name.ts.net`, `ghcr.io/OWNER/...`), create
the Secrets each header lists, prepare the `/srv` directories with the owners given in the header, then
`kubectl apply -f <workload>.yaml -f <workload>-networkpolicy.yaml` per namespace.

## Next steps

- Hardware transcoding for Jellyfin with Intel Quick Sync (`/dev/dri`), then resource limits sized from real usage.
- GitOps (Flux or Argo CD) instead of `kubectl apply` by hand.
- Off-site, encrypted backups of the hostPath data with restic, with the same restore rehearsal as n8n.
- Admission policy (Kyverno or Pod Security Admission in `restricted` mode) to enforce the hardening rules above
  instead of relying on review.
