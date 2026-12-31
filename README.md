# IPFS/IPNI worker nodes

Ansible base preparation for three geographically distributed hosts that will
run IPFS-related services (needle, a bootstrapper node, and the "content
cluster" node serving website content and documentation).

`site.yml` prepares the boxes; `routing.yml` deploys the routing service
(needle, the primary workload, behind an Envoy origin for Cloudflare);
`bootstrap.yml` deploys the public bootstrap nodes; `content.yml` deploys the
content cluster node (kubo + ipfs-cluster, one cluster peer per box) that
hosts the website content.

| Box    | Site      | IP              | Role                   |
|--------|-----------|-----------------|------------------------|
| sing-1 | singapore | 5.199.165.77    | standalone k3s cluster |
| lith-1 | lithuania | 46.166.169.131  | standalone k3s cluster |
| chic-1 | chicago   | 84.32.48.211    | standalone k3s cluster |

The **box** name is the inventory name, hostname, k3s node name and kubeconfig
context. The **site** is the location, carried as the `site` variable and the
`site=` node label, so a second box in the same place (e.g. `chic-2`) shares a
site without sharing an identity.

Each host: Ubuntu 24.04 LTS, 32 cores, 123 GiB RAM, 2 × 894 GiB NVMe.

## Why three clusters instead of one

These sites are 150–250 ms apart. etcd's raft defaults assume a 100 ms
heartbeat and a 1000 ms election timeout, so a single control plane stretched
across all three would suffer constant leader elections and slow writes. The
IPFS workloads do not need shared cluster state, so each host runs its **own
independent single-node k3s cluster**. Geographic redundancy belongs above
Kubernetes (DNS/anycast), not inside it.

## Quick start

```bash
ansible-playbook site.yml                  # all three hosts
ansible-playbook site.yml -l chic-1        # one host
ansible-playbook site.yml --tags hardening # one concern
ansible-playbook site.yml --check --diff   # dry run
```

The playbook is idempotent and safe to re-run.

**Controller prerequisites.** `ansible-core` with the `community.general` and
`ansible.posix` collections, and `kubectl` for the tunnel scripts. A **first**
run against a freshly provisioned box also needs `sshpass` installed on the
controller: site.yml falls back to root when the admin key does not work yet,
by key from your ssh-agent if the box takes it (no `sshpass` needed), otherwise
with the root password, and Ansible shells out to `sshpass` for that
(`ansible.cfg` keeps `password` in `PreferredAuthentications` for the same
reason). Once hardening has run, every later connection is key-based and
`sshpass` is no longer used.

**Rollout mode.** `production_rollout` in `group_vars/ipfs_nodes/main.yml` is
`true`: these boxes serve real traffic behind delegated-ipfs.dev. `-e
production_rollout=false` rolls every box at once, for a box or fleet that
carries no traffic. With it true, `routing.yml`, `bootstrap.yml`,
`content.yml` and `k3s-upgrade.yml` roll one box at a time, and `routing.yml`
additionally gates each needle instance on its warm-up: seconds when it
restores its address book and routing table snapshots, up to an hour on a
cold start (see "Capacity: four needle instances per box"). Every box is a whole site with no failover between them,
so a simultaneous rollout in production is a full outage. `site.yml` has no
warm-up, but it also goes one box at a time, and stops at the first box that
fails or where the admin user can no longer get in (see "Running playbooks
from CI").

## Accessing the clusters

The k3s API server is **not exposed to the internet** — ufw denies 6443. Access
goes over an SSH tunnel:

```bash
./scripts/kubectl-tunnel.sh chic-1
export KUBECONFIG=$(pwd)/kubeconfigs/.chic-1-tunnel.yaml
kubectl get nodes
```

Each box's kubeconfig names its cluster, user and context after the box, so
all three can be merged into a single `KUBECONFIG` without colliding.

## What the playbook does

**`common`** — hostname, UTC, full apt upgrade, base packages, chrony,
unattended security upgrades (no automatic reboots: these nodes should be
drained deliberately). Disables swap, since kubelet behaves unpredictably with
it and 123 GiB of RAM makes it unnecessary. Applies sysctl tuning for libp2p's
very high connection counts and QUIC/UDP throughput, and raises file descriptor
limits to 1048576.

It **reserves every host-network listener port** (`net.ipv4.ip_local_reserved_ports`).
These ports sit inside the ephemeral range, so without the reservation any
outbound socket could take one as its source port. A `Recreate` restart would
then fail to re-bind with "address already in use". Update the list in
`group_vars` whenever a host-network port is added.

It also binds **Postfix to loopback only**. The provider image left an MTA
listening on `0.0.0.0:25`, which is an unnecessary abuse target on a fresh host.

**`storage`** — formats the second, blank NVMe and mounts it at `/data`, then
points k3s's local-path provisioner there so IPFS blockstores never compete
with the OS disk.

> The two NVMe devices are **not** named consistently across hosts — chic-1
> has its OS on `nvme1n1` while the others use `nvme0n1`. The role therefore
> identifies the target by shape (a whole NVMe with no partition table, no
> filesystem signature, and no mount) and **refuses to run** unless exactly one
> candidate is found. It never selects a disk by name.
>
> Every storage check reads live state (`blkid`, `lsblk`, `findmnt`), never
> cached Ansible facts. Facts are cached for an hour, and a cache written before
> `/data` existed would otherwise make the in-use data disk look blank. Once a
> volume labelled `ipfsdata` exists, the format step is skipped outright.

**`hardening`** — creates the `ipni` admin user with the operators' keys and
passwordless sudo, then locks SSH down to key-only with root login disabled,
enables ufw with a default-deny inbound policy, and configures fail2ban.

> **The key files are the single source of truth.** `authorized_key` runs with
> `exclusive: true`, so any key added to the `ipni` account by hand is removed
> on the next run. `admin_pubkey_file` in `group_vars` lists committed public
> key files in `keys/` (`takgn.pub`, `nymd.pub`, `byo.pub`, the 1Password-only
> `break-glass.pub`, and CI's `github-actions.pub`), so the result does not
> depend on who runs it. To give someone access, commit
> their public key there and add it to the list rather than editing the host.
> Do it **before** the run that would otherwise strip their key.

fail2ban is kept mainly to cut log noise: with password authentication
disabled there are few credential guesses left for it to ban.

**CVE-2026-98432.** Until the boxes run a kernel with the fix, an nft table of
its own, `inet cve_2026_98432`, drops IPv4 TCP that carries IP options (the
bug's trigger is a SYN with them) and strips the MPTCP option from SYNs, so
MPTCP clients fall back to plain TCP. nft strips only the first matching
option, so a SYN still carrying one after that (built with two) is dropped.
Whether to reload is decided from the live table, compared with the file
loaded into a throwaway network namespace, so a run interrupted between
writing the file and loading it is put right by the next run. It hooks
prerouting at raw priority,
ahead of conntrack and kube-proxy, so it covers pods as well as the host. It
is loaded by `cve-2026-98432-filter.service`, not `nftables.service`: Ubuntu's
`/etc/nftables.conf` starts with `flush ruleset`, which would wipe the rules
k3s, ufw and fail2ban keep in nf_tables.

`cve_2026_98432_mode` in `group_vars` picks what it does: `count` matches and
counts only, `enforce` drops and strips, `off` removes it. Loading it changes
no other table and restarts nothing, so there is no needle warm-up. Roll it
out as:

1. `count` everywhere, then read the counters for an hour or so:
   `sudo nft list table inet cve_2026_98432`. Anything counted is an attack
   attempt or traffic that `enforce` would drop; know which before going on.
2. `enforce` on one box first (`cve_2026_98432_mode: enforce` in its
   `host_vars`), then the group default. To prove it from outside, use a port
   anyone can reach (22, or a needle libp2p port), not 443, which only
   Cloudflare can reach:
   `sudo nping --tcp -p 22 --ip-options R <ip>`. Before `enforce` it should get
   a SYN-ACK; if it gets nothing even then, something on the path already
   drops IP options and the test proves nothing. After, no SYN-ACK, and the
   drop counter on the box goes up.

   In practice the paths tried so far (an operator's ISP, lith-1 to sing-1)
   drop IP options before they reach the box, so the external test proves
   nothing. What does: on the enforcing box itself, as an unprivileged user,
   connect to the box's own public IP with the record-route option set
   (`setsockopt(IPPROTO_IP, IP_OPTIONS, b"\x07\x07\x04\x00\x00\x00\x00\x00")`
   in Python). The traffic goes over `lo` and through the same prerouting
   hook, so the connect times out and the drop counter rises by one per SYN,
   while a plain connect to the same port succeeds. Only do this on a box that
   already enforces: on one that only counts, the SYN reaches the unfixed
   kernel.

To watch for attempts on a box:
`sudo tcpdump -ni any 'tcp[tcpflags] & tcp-syn != 0 and ip[0] & 0xf != 5'`.
Undo instantly with `sudo systemctl stop cve-2026-98432-filter`, which deletes
the table; set `off` to remove it for good once the fixed kernel is in.
On the IPFS boxes the fixed kernel is the HWE 7.0 line (`7.0.0-43` or later,
see "Which kernel the IPFS boxes boot"); the 6.17 kernels they ran until then
are never fixed.

**sf and sf2** (ipni/infra's indexers) get the same filter from `cve.yml`,
which runs only these tasks, on the `infra_boxes` group. Those boxes are not
ours to harden: they stay out of `ipfs_nodes`, and nothing else here targets
them. It runs from CI (see "Running playbooks from CI"), as CI's own account
there, `ipni-ci`, which `cve.yml` creates and keeps. From an operator's
machine it signs in as their shared `user` account on port 5222, whose sudo
wants its password, so it takes `-K`:
`ansible-playbook cve.yml -K --check --diff -l sf`, then without `--check`.
Their mode is `cve_2026_98432_mode` in `group_vars/infra_boxes/main.yml`,
rolled out the same way: `count`, then `enforce` one box at a time; both
enforce since 2026-10-30. To prove it, use the on-box test above as `user`
(no sudo needed to run it). Both run Debian 12 with nft 1.0.6, and both have
loaded the enforce ruleset in a throwaway namespace. The real fix is Debian's
`6.1.190-1` kernel and a reboot.

The provider's unused **`ubuntu` account (uid 1000, in `sudo`) is removed**.
Several container images run as uid 1000, including k3s's own
metrics-server, and a container escape as that uid should not land in a
privileged login. Console recovery uses `root`.

The task order is load-bearing:

1. create the admin user, install the key, grant sudo
2. **prove** key login + sudo works — a hard gate that aborts the play on failure
3. allow SSH through ufw, *then* enable ufw
4. only now disable root login and password authentication

If step 2 fails, the play stops while password auth is still enabled, so the
host stays reachable. Step 3's ordering matters just as much: enabling a
default-deny firewall before allowing SSH would lock everyone out.

**`k3s`** — installs **k3s v1.36.4+k3s1** (the stable channel, checked
2026-09-15) as a standalone single-node cluster, disables traefik (ingress is
chosen deliberately when services land), enables **Secret encryption at rest**,
waits for the node to become Ready, and fetches a per-box kubeconfig. It
installs but never upgrades: if a box runs a different version than
`k3s_version`, the role fails and points to `k3s-upgrade.yml`. If the node name
changes (as when the boxes were renamed), leftover node objects are removed:
those with this box's own IP (the same machine under its old name) and any
that are not Ready. A Ready node on another IP is never deleted.

**Upgrading k3s.** Add the latest patch of each minor version you need, up to
the stable channel, to `k3s_upgrade_path` in `group_vars/managed_boxes/main.yml`,
and set `k3s_version` there to the last entry — the playbook refuses to run
unless the two agree, so the target and the route to it stay in step. Then run
`k3s-upgrade.yml`. Look versions up at
`https://update.k3s.io/v1-release/channels`, never from memory.

- Kubernetes does not support skipping minor versions, so the playbook refuses
  to.
- Every step backs up `/var/lib/rancher/k3s/server` (datastore, token, CAs,
  encryption keys) to `/var/lib/rancher/k3s-backups`.
- The installer runs with `INSTALL_K3S_SKIP_START`. When the installer starts
  k3s itself, it first flushes every `KUBE-*`/flannel iptables rule.
- Each step waits for the node version, Ready, and every deployment.
- Rolling back to an older minor needs the backup taken on that minor.
- Each step records every container ID first and compares afterwards. A
  container replaced outside `kube-system` fails the box, so the next box is
  not touched; one replaced inside it is reported.

**Do containers restart on a k3s upgrade?** Normally not, from 1.31 on. This was
checked against k3s's docs and the source of k3s and Kubernetes, not measured on
a box, so the check above is what proves it on each hop.

Why they survive: the unit has `KillMode=process`, so stopping k3s kills only
k3s itself. Its containerd child dies with it (`Pdeathsig`), but each container
has its own shim process, which keeps running and which the new containerd
reconnects to. A running container keeps its old shim and runc until it is
replaced. k3s's docs say containers continue while k3s is stopped. The kubelet
then decides from two checks, and neither looks at its own version or at the
pause image: the container hash (since 1.31 only the name and image, unchanged
through 1.37) and `PodSandboxChanged`. Readiness is carried over a kubelet
restart for containers that were already ready.

Where containers **do** restart, or traffic is otherwise touched:

| Case | What happens |
|---|---|
| Crossing 1.30 to 1.31 | The hash changed, so every container on the node restarts. Any box still below 1.31 hits this once (sf and sf2, on 1.28, would). |
| A later Kubernetes changes the hash again | The same, with no warning. Upstream only supports draining before a minor kubelet upgrade, and declined to treat this as a breaking change. |
| k3s's packaged components get a new image | Those pods roll: CoreDNS (1.36.4 to 1.37.2 moves it from 1.14.6 to 1.14.7) and, where enabled, Traefik, metrics-server, local-path and servicelb's `svclb` pods. |
| A new pause image | Existing pods keep theirs; only new pods get it. Not a restart. |
| A containerd bug | Has happened: k3s issue 6809 restarted non-host-network pods because CNI state was lost. Read the release notes. |
| The API server and kubelet are down for the backup and restart | Containers run on, but nothing is restarted if one crashes, and anything calling the API sees errors: Argo CD, operators, pods that watch. |
| A reboot or `k3s-killall.sh` | Everything restarts. |

## Indexer boxes

The `indexers` group holds indexers built by this repo: Debian stable, standalone
k3s, built by `site.yml` and upgraded by `k3s-upgrade.yml`. No other playbook
reaches them. They share the fleet's settings through `managed_boxes`, the parent
of `ipfs_nodes` and `indexers` (`group_vars/managed_boxes/main.yml`); a value in
`group_vars/indexers/` or `host_vars/<box>/` overrides it. What runs on the box
comes from ipni/infra through Argo CD. sf and sf2 are not part of this.

**Storage** is per box, in `host_vars/<box>/main.yml`. `storage_mode` is
`ext4_blank_nvme` (as on the IPFS boxes) or `md_xfs` (one md array over a
partition on each disk, XFS on it, from `storage_md`). Indexers mount their data
at `/ipni`, the path ipni/infra's indexer manifests use. `md_xfs` never
recreates anything: an existing array or filesystem is left alone, a member with
any signature stops the run, `mdadm --create` gets no force flag, and a run from
CI refuses to create an array at all.
k3s will not start until the data volume is mounted, so pods cannot write to the
OS disk after a failed import or assembly.

**The indexer test layout** (`indexers-chic1`, three 15.36 TB NVMe), meant to become
the layout for sf and sf2 once it has proved itself. `indexers-amst1`
(Amsterdam, three 15.36 TB Kingston SEDC3000ME NVMe) is built the same way:

| Part | Where | Layout | Filesystem |
|------|-------|--------|------------|
| EFI | partition 1 on each disk | the installer's | vfat |
| OS, 300 GB | partition 2 on each disk | md RAID1 over the three | ext4, `/` |
| Data, the rest (about 27 TiB) | partition 3 on each disk | md RAID5 over the three | XFS, `/ipni` |

The OS part is the install: the provider's custom partitioning or a Debian
install from the console, with the rest of each disk left unallocated. Ansible
cannot repartition a running root. `site.yml` then does the data part: it creates
partition 3 after the last partition on each disk (only if every disk has at
least `storage_md_min_free_gib` free and a GPT table), checks the three are
blank, creates the array, records it in `mdadm.conf` and the initramfs, and
formats XFS with 4 KiB sectors, which `mkfs.xfs` aligns to the RAID stripe by
itself. The array's first resync runs for hours afterwards; it is usable
meanwhile.

**Switch the drives to 4096-byte sectors before the install.** Drives often
ship on 512-byte sectors and offer 4096, which their makers rate faster (the
Micron 7450s here: 512 "Good", 4096 "Best"). Switching erases the drive, so it
is done from the provider's rescue system before the OS goes on, never from the
installed OS:

```bash
nvme id-ns -H /dev/nvme0n1 | grep 'LBA Format'   # which format number is 4096
mdadm --stop --scan                              # if the rescue system assembled the old RAID
nvme format /dev/nvme0n1 --lbaf=<n>              # each drive; erases it
lsblk -d -o NAME,PHY-SEC,LOG-SEC                 # LOG-SEC 4096 on each
```

`<n>` is the format with a 4096-byte data size and no metadata, and it differs
between drives: 1 on the Micron 7450s, 2 on indexers-amst1's Kingstons, where 1
is 512 bytes with 8 of metadata. Read it from the first command; never assume it.

Cherry's Debian 13 reinstall boots on 4096-byte drives (indexers-chic1 and
indexers-amst1, 2026-11). A
`PHY-SEC` of 262144 on the 7450s is their preferred write size, not a sector
size; partitions on whole MiB and the 512 KiB chunk are multiples of it.

To try a different data layout on the same box, stop k3s, unmount `/ipni`, and
stop and clear the array by hand; the role will not do that.

**Building a box.** Add it to `indexers` with its `host_vars`, on a branch. With
the root key in your agent (`ssh-add`), and an admin key from `keys/` too:

```bash
ansible-playbook site.yml -l <box>
```

A dry run cannot get far on a box this new: the access gate needs the admin user
to exist and later tasks need packages installed. So check the box with read-only
commands first. Then pin its host key in `inventory/known_hosts` and merge. **Do
not merge before the build**: CI refuses an unhardened box, and its `site.yml` runs
would fail until the box is built and pinned. If root takes neither your key nor
`vault_root_password` (which only `ipfs_nodes` can see), the run stops there.

### Package updates and reboots

| | IPFS boxes (Ubuntu) | Indexers (Debian) |
|---|---|---|
| What updates | `unattended-upgrades`, daily, with Ubuntu's default allowlist: `noble`, `noble-security`, and the ESM security origins `noble-apps-security` and `noble-infra-security`. In practice that is security fixes: `noble` is the release pocket, which does not change after release, and the ESM origins only apply on a box attached to Ubuntu Pro, which these are not. Never `noble-updates`. | `unattended-upgrades`, daily: Debian stable, its security archive and `-updates`. Never backports. |
| Reboots | Never automatic. | Never automatic. |
| Services | Packages that restart their own service on upgrade still do (ssh, chrony, fail2ban). Established SSH sessions survive. k3s is not an apt package, so apt never restarts k3s or containers. `needrestart` only lists what is left running on old libraries. | Same. |
| Kernels | Installed but inactive until a reboot. | Same. |

**Which kernel the IPFS boxes boot.** `common` installs
`linux-generic-hwe-24.04`, Ubuntu's HWE kernel line for noble (7.0 since
2026-11), and removes `linux-generic-6.17`, the meta-package Cherry's image
ships, which stays on 6.17 forever. Ubuntu stopped fixing 6.17, and GRUB boots
the highest installed version, so without this a reboot lands on 6.17 again.
Removing the meta-package removes no kernel: the old ones stay installed as a
fallback in GRUB's "Advanced options" until someone purges them. Check what a
box will boot before rebooting it:

```bash
ansible ipfs_nodes -u ipni -m shell -a 'uname -r; ls -1 /boot/vmlinuz-* | sort -V | tail -1'
```

Two things on Cherry's images silently stopped this, both found on 2026-11-11:

- **Ubuntu: periodic apt switched off.** The image ships
  `/etc/apt/apt.conf.d/docker-disable-periodic-update` with
  `APT::Periodic::Enable "0"`. It sorts after everything of ours, so the
  timers fired and did nothing. `common` deletes it.
- **Debian: relabelled suites.** Cherry's mirror rewrites `Label:` (to
  `debian trixie-security` and so on), so Debian's default
  `label=Debian-Security` patterns matched nothing and unattended-upgrades
  reported "No packages found" every day. `group_vars/indexers` matches by
  origin and codename instead, which hold on Cherry's mirror and on Debian's.

`common` keeps `apt-daily.timer` (refreshes the lists) and
`apt-daily-upgrade.timer` (installs) enabled and running. It then asks apt what
it settled on (`apt-config shell` for `APT::Periodic::Enable`,
`APT::Periodic::Update-Package-Lists` and `APT::Periodic::Unattended-Upgrade`)
and fails the run if periodic apt is off, the lists are not refreshed daily or
unattended upgrades are not on, the way `hardening` checks `sshd -T`. needrestart's
list-only setting goes in before any of this, so no unattended run on a box ever
uses Ubuntu's restart-everything default. The check is skipped in a dry run. It cannot see
an origin pattern that matches nothing; for that, look at
`/var/log/unattended-upgrades/unattended-upgrades.log` and
`apt list --upgradable` on the box.

**Where the IPFS boxes' packages come from.** `common` writes
`/etc/apt/sources.list.d/ubuntu.sources` (`templates/ubuntu.sources.j2`): the
release, `-updates` and `-backports` from Cherry's mirror, signed with
Cherry's key, as the image has them, and `<release>-security` from
`security.ubuntu.com`, signed with Ubuntu's own key (`ubuntu-keyring`), as on a
stock Ubuntu install. `repo.cherryservers.com` resolves to a mirror inside each
datacenter, and one of them stopped updating for weeks. `apt-get update` kept
"hitting" the old index without an error, so unattended-upgrades on that box
quietly found nothing to install while the other boxes kept getting fixes.
Taking the security pocket from upstream means a fix never waits on a mirror.
It costs a little outbound traffic. If `security.ubuntu.com` is unreachable,
unattended-upgrades finds nothing new that night and catches up on the next
run, but a `site.yml` run stops on the box where the refresh fails (after
three tries) rather than carrying on without a security index.

A security update that needs a version only `-updates` has stays pending:
unattended-upgrades does not install from `-updates` (see the table above),
whether or not the mirror has it. Upgrade that one by hand. Ubuntu builds
security updates against the release and security pockets, so this is rare.

The URIs and keyrings are `common_apt_*` in `roles/common/defaults/main.yml`.
The indexers keep their Debian image's sources.

**How old the package lists are.** An apt hook writes two timestamps to
`/var/lib/node_exporter/textfile/apt-lists.prom` after every package-list
refresh, on every box:

| Metric | What it is | Old means |
|---|---|---|
| `node_apt_security_lists_timestamp_seconds` | When the newest `<release>-security` index on the box was published (the `Date:` of its `InRelease`; 0: none). | The box's security source is stale or unreachable, or the archive has simply published nothing new. |
| `node_apt_lists_refresh_timestamp_seconds` | The last refresh in which at least one source answered (`common_apt_refresh_stamp`, touched by apt's `Post-Invoke-Success`, which runs even when another source failed; 0: none yet). | The refresh is not running at all, or no source answers. One unreachable source does not show here. |

They are timestamps rather than ages, so they keep getting older when the
lists stop refreshing; the age is `time() - <metric>`. A quiet archive also
makes the first one grow, and how quiet `noble-security` can get has not been
measured yet. Three alerts between them cover the failures:

- one IPFS box's security index more than a day behind another's (they all
  read the same upstream index): one box's source is stale or unreachable;
- the refresh timestamp more than a day or two old: the refresh has stopped;
- the security index older than a generous fixed age, a week say: the backstop
  for `security.ubuntu.com` being unreachable from every box at once, which
  the first alert cannot see. Tighten it once the `Date:` has been watched for
  a while.

Like `node_reboot_required`, these reach Prometheus only once
ipni/infra's node-exporter reads the textfile directory, and the alerts belong
with the fleet rules there. Until then, on the box:

```bash
ansible ipfs_nodes -u ipni -m shell -a 'cat /var/lib/node_exporter/textfile/apt-lists.prom'
```

A pending reboot shows in three places: `/var/run/reboot-required`, the `reboot:`
line in every `site.yml` summary, and the `node_reboot_required` metric, which an
hourly timer writes to `/var/lib/node_exporter/textfile/reboot.prom`. The metric
reaches Prometheus only once ipni/infra's node-exporter is given that directory
(`--collector.textfile.directory`, with a host mount) and an alert is added.

The metric is written on indexers only (`common_reboot_reporting`); the IPFS
boxes have the marker file and the summary line.

To reboot: one box at a time. Every container restarts, needle included, and
needle stays degraded for tens of minutes after it is Ready, so reboot an IPFS
box only once needle is warm on the other two.

## needle

[needle](https://github.com/ipni/needle) is IPNI's fork of
[ipfs/someguy](https://github.com/ipfs/someguy), a Delegated Routing V1 HTTP
server (`/routing/v1/providers`, `/peers`, `/ipns`, `/dht/closest/peers`). It
answers lookups from the Amino DHT (accelerated client) and cid.contact.

```bash
ansible-playbook routing.yml                  # needle + origin, all boxes
ansible-playbook routing.yml -l chic-1        # one box
ansible-playbook routing.yml --tags needle   # needle only
ansible-playbook routing.yml --check --diff   # dry run, validated by the API server
```

Manifests live in `k8s/needle/` (kustomize, same conventions as
`storetheindex/deploy`). The role opens the libp2p port, ships the manifests,
applies them, waits for the rollout and checks `/version` on the box.

**Version:** `ghcr.io/ipni/needle:v1.1.0`, pinned by index digest in
`k8s/needle/kustomization.yaml`. To upgrade, change the digest.

At v1.0.0 the fork was renamed to needle: module `github.com/ipni/needle`,
image `ghcr.io/ipni/needle`, `NEEDLE_` env prefix and `needle_` metric prefix
(no `someguy_` aliases). It is a hard fork, not a re-tag of upstream
`ghcr.io/ipfs/someguy`; the build carries everything the earlier ipni builds
did - pprof, per-router timing metrics, the cached address book snapshot, the
negative TTL with singleflight, the DHT tail budget, the DHT crawl snapshot,
the accelerated-ready gauge, and the FindPeer grace and dial timeout - and is
built against `github.com/ipni/go-libp2p-kad-dht v0.42.2-ipni.2`. Each change
is off unless the matching `NEEDLE_*` variable in the kustomization turns it on.
See that repo's `FORK.md` for what the kad-dht fork carries and why.

**Design points, and why**

- **`hostNetwork: true`.** needle has no option to announce an address, and
  libp2p advertises the addresses it sees on its interfaces. On the pod network
  those are unreachable `10.42.x` addresses. With the host network each box
  advertises its public IP on TCP, QUIC, WebTransport and WebRTC.
- **Ports.** libp2p on **4004-4007 tcp+udp is open** to the internet, one pair
  per instance. The HTTP APIs listen on **127.0.0.1:8190-8193 only**, the host's
  loopback, where their single client (the Envoy origin, also `hostNetwork`)
  lives. They are unreachable from any interface even without the firewall.
  There is deliberately no Service for them.
- **Four instances per box, so a restart is no longer an outage.** `needle`,
  `needle-b`, `needle-c` and `needle-d` own 8190-8193 (API, loopback) and
  4004-4007 (libp2p). Envoy round-robins across them, health-checks each on
  `/version`, and ejects one that stops answering (verified: with an instance
  scaled to zero, 40/40 requests still returned 200). Each Deployment is still
  `Recreate` - with `hostNetwork` a second pod cannot bind the same ports - but
  only one instance is down at a time, so a rollout costs a quarter of the
  box's capacity rather than all of it. That matters because Cloudflare does
  **not** cover a gap: responses are not cached (`cf-cache-status: DYNAMIC`),
  so needle's `stale-if-error` header has no effect. There is no preStop
  pause: with no Service in front, it would only lengthen rollouts.
- **Upstreams.** The DHT plus the autoconf default endpoints, which means
  cid.contact for providers. **These boxes must never be configured as an
  upstream of cid.contact**, or provider lookups would loop.
- **No persistent state.** needle keeps no identity or datastore on disk
  (`--datadir` holds only the autoconf cache, and the address book is purely
  in-memory with a 48h TTL). Each restart gets a new PeerID - which is why four
  instances get four separate DHT identities - and re-crawls, about 1-2 minutes
  before the accelerated client is ready. Requests are served during the crawl
  through the standard client, but the *address book* takes about an hour of
  real traffic to refill, and idle time refills nothing.
- **Memory.** The libp2p resource manager defaults to 85% of *host* RAM,
  ignoring the pod limit. It is capped explicitly at 16 GiB per instance, below
  the 21 GiB container limit, with `GOMEMLIMIT=20GiB`.
- **Health checks.** needle has no health endpoint, so the probes use `/version`.
- **Runs as uid 10001,** a uid with no account on the host, rather than the
  image's default 1000.

**Resources.** About 70% of each box is reserved, split four ways: 6 CPU and
20 GiB requested per instance, 24 CPU and 80 GiB per box, 21 GiB memory limit
each, no CPU limit (to avoid throttling). The remaining ~30% is for the
bootstrapper, the content cluster node and the OS. Memory is a reservation, not
measured need - four instances serving 894 req/s held 1.2-1.5 GiB each. The CPU
floor is measured: the same run used 4.4-4.9 cores each, 18.2 of 32.

**Rolling needle.** Both the one-at-a-time order and the warm-up gate hang off
`production_rollout`, which is **`true` today** in
`group_vars/ipfs_nodes/main.yml`: the boxes are live behind delegated-ipfs.dev.
So the default run - the one you get with no `-e` at all - rolls one box at a
time, one instance at a time, each warmed up before the next is touched.
`-e production_rollout=false` rolls all four instances on all three boxes
simultaneously, which is a full outage now that they carry traffic.

| | boxes | instances per box | warm-up gate | cost |
|---|---|---|---|---|
| `-e production_rollout=false` | all at once | all four at once | no | ~5 min, fleet-wide outage |
| `-e needle_rollout_wait_warm=false` | one at a time | one at a time | no | ~6 min/box, no outage |
| `production_rollout=true` (today, the default) | one at a time | one at a time | yes | hours/box, no outage |

With the gate on, each instance waits for its address book to reach
`needle_warm_min_peers` before the next instance - or the next box - is
touched, so the box never drops below three quarters of *warm* capacity. The
middle row is the break-glass path for an urgent fix. It still avoids an
outage - Envoy ejects whichever instance is down and serves from the other
three - but it does not avoid the degradation: by the time the last instance
rolls, all three still up were themselves restarted within the previous few
minutes, so the box answers everything and answers it slowly for about an hour.

```bash
# break glass: one instance at a time, no warm-up wait (~6 min/box)
ansible-playbook routing.yml -e production_rollout=true -e needle_rollout_wait_warm=false
```

Note that `routing.yml` runs the `needle` role before `route_origin`, so the
**first** run that introduces a new instance is still a full outage for the box:
Envoy only learns the new endpoints when the origin role applies, one role
later. The no-outage property holds from the second run onward.

`needle_instances` (default 4) lowers the count: the extra Deployments are
deleted and their firewall ports closed. It is not a full revert on its own -
see `roles/needle/defaults/main.yml` for what else has to change.

## Public endpoint: route-<box>.ipni.io

The public names deliberately avoid "needle", since the implementation may
change.

```
client -> Cloudflare (proxied, Full strict) -> :443 Envoy on the box -> 127.0.0.1:8190 needle
```

| Box    | Hostname             |
|--------|----------------------|
| sing-1 | route-sing-1.ipni.io |
| lith-1 | route-lith-1.ipni.io |
| chic-1 | route-chic-1.ipni.io |

Each box also has a DNS-only (unproxied) `-origin` name pointing straight at its
IP. These are used only as the Host override of the `delegated-ipfs.dev` load
balancer, because Cloudflare refuses an override that does not resolve to the
origin IP; the proxied names above resolve to Cloudflare.

| Box    | Origin hostname             | IP             |
|--------|-----------------------------|----------------|
| sing-1 | route-sing-1-origin.ipni.io | 5.199.165.77   |
| lith-1 | route-lith-1-origin.ipni.io | 46.166.169.131 |
| chic-1 | route-chic-1-origin.ipni.io | 84.32.48.211   |

Envoy (`k8s/route-origin`, `roles/route_origin`, v1.39.1 pinned by digest)
terminates TLS with a **Cloudflare Origin CA certificate**.

- **Paths are allowlisted, not blocklisted.** Only `/routing/v1/*` and
  `/version` reach needle. Everything else returns 404, including
  `/debug/metrics/prometheus`, which shares a port with the API.
- **Paths are canonicalized before matching** (`normalize_path`,
  `merge_slashes`, escaped slashes rejected with 400). Without this,
  `/routing/v1/../debug/...` matched the allowlisted prefix and was forwarded
  unchanged. `/debug` stayed hidden only because needle happened to redirect
  unclean paths.
- **Host allowlist.** Only the three `route-<box>.ipni.io` names and the three
  `route-<box>-origin.ipni.io` load balancer Host overrides are served, on every
  box; any other Host gets **421**. The list is `domains` in
  `k8s/route-origin/envoy.yaml.j2`.
- **The Cloudflare IP allowlist is not authentication.** ufw allows 443 only
  from Cloudflare's published ranges (pinned in
  `roles/route_origin/defaults/main.yml`). But *any* Cloudflare account can
  proxy its own hostname to these IPs and connect from those same ranges. The
  Host allowlist stops casual misuse. The real fix, **Authenticated Origin
  Pulls, is prepared but deferred** (see "Deferred: Authenticated Origin Pulls"
  below) until it is clear which Cloudflare zones will send traffic here.
  Until then, another Cloudflare account that rewrites Host can still reach
  needle through these origins. The data is public, but that bypasses any
  `ipni.io` zone controls such as rate limiting.
- **Envoy runs with `hostNetwork` so the ufw rule applies at all.** Traffic to a
  LoadBalancer or hostPort is DNATed into the FORWARD chain, where kube-proxy
  accepts it before ufw sees it. With `hostNetwork` the traffic goes to the
  host's INPUT chain and ufw enforces it. Verified: a non-Cloudflare IP is
  dropped (logged as `UFW BLOCK ... DPT=443`). Stale Cloudflare rules are
  removed automatically, and `scripts/check-cloudflare-ranges.sh` compares the
  pinned list with Cloudflare's API (exit 1 on drift).
- **IPNS publishing is open, deliberately.** `PUT /routing/v1/ipns/{name}`
  reaches needle, matching production `delegated-ipfs.dev`. Records are
  self-certifying, but each PUT fans out to the DHT, so it has its own small
  rate limit.
- **Rate limits.** A Cloudflare rate limiting rule limits per client. Envoy
  adds per-box ceilings that still apply if Cloudflare is bypassed:
  - lookups: 1,000 req/s, burst 2,000;
  - IPNS PUT: 20 req/s, burst 50.

  Over the limit, Envoy returns **429** with `x-local-rate-limit`. These are
  **starting values, not measured capacity**; tune them before production
  traffic arrives. Circuit breakers are 20,000, matching the downstream
  connection cap and well under loopback's ~64k source ports.
- **Streaming and timeouts.** NDJSON responses stream unbuffered (first byte in
  about 0.1s). The route timeout is 60s: above needle's 25s lookup cap, below
  Cloudflare's 100s proxy timeout.
- **Binding 443 as non-root.** Kubernetes does not give added capabilities to
  non-root processes. The role instead sets the host's
  `net.ipv4.ip_unprivileged_port_start=443`. This lets *any* host process bind
  443–1023. That was accepted over moving Envoy to 8443 with a Cloudflare Origin
  Rule: these boxes are single-tenant, and a process without the origin
  certificate would be rejected by Full (strict) anyway.

### Certificate

- **Private key:** generated locally, stored only in
  `group_vars/ipfs_nodes/vault.yml`.
- **CSR:** `certs/route-origin.csr`.
- **Certificate:** issued by Cloudflare from that CSR, stored at
  `certs/route-origin.crt`. It is public, so it is committed. It covers
  **`*.ipni.io`** and is valid until 2041-09-10. Cloudflare issues for the
  hostnames entered in its dashboard, not the CSR's list. The wildcard covers
  every `route-<box>.ipni.io`, and the hostname check understands wildcards.
  **Accepted trade-off:** a key leaked from any box would be a valid origin
  identity for every `ipni.io` hostname using Full (strict). Authenticated
  Origin Pulls is the stronger control. To narrow it, reissue for the three
  exact names; the preflight handles exact names too.
- **TLS secret:** created from the vault straight into Kubernetes. The key is
  never in a manifest or a plaintext file.

**Preflight.** Before touching a box, the role checks:

- the certificate matches the vaulted key;
- it covers the box's hostname;
- it has more than 30 days left;
- with AOP enforced only: the origin-pull client certificate chains to our CA
  and has more than 30 days left.

**After deploy** it checks that Envoy serves exactly that certificate (by
SHA-256 fingerprint), then runs `roles/route_origin/tasks/verify.yml`:
allowlisted and hidden paths, IPNS PUT reaching needle, four path-traversal
cases, and a wrong Host (421). With AOP enforced it also checks that a
connection without the client certificate is refused. Any unexpected result
fails the deploy.

**Renewal.** Replace `certs/route-origin.crt` and run
`ansible-playbook routing.yml --tags origin`. Envoy restarts to load it.

### Cloudflare configuration (manual, `ipni.io` zone)

1. Proxied A records: `route-sing-1` → `5.199.165.77`,
   `route-lith-1` → `46.166.169.131`, `route-chic-1` → `84.32.48.211`.
2. The Origin CA certificate from the CSR, as above.
3. SSL mode **Full (strict) via a Configuration Rule scoped to these three
   hostnames**: Rules → Overview → Create rule → Configuration Rule, filter
   Hostname *is in* the three names, then set **SSL → Strict** and Deploy. Not
   zone-wide: `ipni.io` has other sites (the apex and `www` are already proxied).
4. **Rate limiting rule:** Security rules → Create rule → Rate limiting rules.
   Match the three hostnames, count per IP, then Block. The Free plan allows
   one rule, a 10s period and a 10s block.

### Deferred: Authenticated Origin Pulls

**Prepared but not enabled.** It waits until it is known which Cloudflare zones
will send traffic to these origins: `ipni.io` today, plus the live router's
zone once the boxes join it. Enforcing it before every such zone presents the
certificate would refuse that zone's traffic.

Already in place:

- **Private CA:** `certs/origin-pull-ca.crt`, valid 10 years. Its key is
  `vault_origin_pull_ca_key`.
- **Client certificate:** `certs/origin-pull-client.crt`, valid until
  2029-09-14. Its key is `vault_origin_pull_client_key`. This is what gets
  uploaded.
- **Role support behind one switch,** `route_origin_aop_enforced` (default
  `false`): certificate preflight, the CA in the TLS secret, and a
  no-client-certificate test that must be refused.

To enable, **in this order**:

1. In **every** zone that proxies to these origins: SSL/TLS → Origin Server →
   Authenticated Origin Pulls → zone-level **Upload certificate**. Paste
   `certs/origin-pull-client.crt` and the key from
   `ansible-vault view group_vars/ipfs_nodes/vault.yml`, then switch zone-level
   AOP **On**. Origins that do not request a client certificate never see it,
   so other sites in the zone are unaffected. Do **not** use Cloudflare's shared
   global AOP certificate: every Cloudflare customer has it.
2. Add to the `DownstreamTlsContext` in `k8s/route-origin/envoy.yaml.j2`:
   ```yaml
   require_client_certificate: true
   common_tls_context:
     validation_context:
       trusted_ca: { filename: /etc/envoy/tls/ca.crt }
     # ...existing alpn_protocols, tls_params, tls_certificates
   ```
3. Set `route_origin_aop_enforced: true`, then run
   `ansible-playbook routing.yml -l chic-1 --tags origin`. Confirm through
   Cloudflare, then roll out to the other boxes.

**If the client certificate expires, Envoy rejects all traffic.** The
preflight fails deploys 30 days before that.

### Comparing with delegated-ipfs.dev

`scripts/routing-compare.sh` is the evidence to gather before asking for any
traffic cutover. It sends the same lookups to the public
`delegated-ipfs.dev` (the baseline) and to each `route-<box>.ipni.io` (the
candidates), all at the same moment. It shows that our boxes return comparable
results at comparable latency. It does **not** prove capacity: it sends one
request at a time.

```bash
./scripts/routing-compare.sh                         # all three boxes, 3 runs each
./scripts/routing-compare.sh --candidate route-chic-1.ipni.io --runs 5
./scripts/routing-compare.sh --out results-$(date +%F).json   # keep for later comparison
```

- **Fixtures** are in `scripts/routing-compare-cids.txt`, one per line:
  `providers|peers|ipns <id> # what it exercises`. They cover well-provided,
  sparse DHT-only, sparse IPNI-only and unprovided content, plus live and
  missing IPNS names and the bootstrapper peer IDs.
- **Output:** a per-fixture table with each endpoint's median result count and
  latency, then a verdict per candidate. `low` means the candidate returned
  fewer than 75% of the baseline's results in *every* run (`--tolerance`). The
  summary gives p50/p95 latency, error rate and the number of `low` fixtures.
- **Exit codes:**
  - 0: every candidate is within tolerance;
  - 1: a candidate is `low` on any fixture, or its error rate is more than 5
    points above the baseline's;
  - 2: the baseline is unreachable, or the arguments are bad.
- **Why results differ.** DHT walks are nondeterministic, so the counts will
  not be identical. A single `low` on a sparse DHT fixture with `--runs 1` is
  often noise. A `low` that repeats across runs on the IPNI-only fixtures means
  the cid.contact upstream is broken. Zero results for the unprovided fixtures
  is expected everywhere.
- **JSON counts are capped at 100.** Well-provided content reads `100` on every
  healthy endpoint, so shortfalls only show on the moderate and sparse fixtures.
- **Every request carries a unique query parameter.** delegated-ipfs.dev
  answers repeat lookups from Cloudflare's cache (`max-age=300`); without the
  parameter, runs 2 and 3 would time a cache hit against our uncached origin.
- **IPNS is requested as `application/vnd.ipfs.ipns-record`.** Both
  implementations answer `application/json` with 406.
- **Latency includes your path to Cloudflare**, the same for every endpoint.
  Box-to-box differences partly reflect where you ran it from.

**A restart no longer costs an hour.** It used to: needle kept no state, so a
restart began with an empty DHT routing table and an empty address book, both
rebuilt only by serving traffic, and until they were our counts and latencies
were understated. That is what this table recorded, on sing-1 at 200 req/s:

| Age | p50 | Address-book hit rate | needle CPU per 30s |
|-----|-----|-----------------------|---------------------|
| 15 min | 5002ms | 51% | 300s |
| 30 min | 2940ms | 58% | 187s |
| 46 min | 2529ms | 61% | 130s |
| 62 min | 2194ms | 69% | 104s |

chic-1 was indistinguishable from its 23-hour state by 69 minutes (p95 588ms,
no rejected lookups, warm CPU).

Since `v0.16.0-ipni.1` both halves of that state survive a restart on the
instance's own PVC - the address book every 15 minutes, the crawled routing
table after every completed crawl - so a restarted instance restores both and
serves properly in seconds. Re-measured on sing-1 at 200 req/s, same conditions:

| Age | p50 | p95 | `needle_cached_addr_book_peer_state_size` |
|-----|-----|-----|--------------------------------------------|
| 2 min | _measured 2026-09-18_ | | |
| 15 min | _measured 2026-09-18_ | | |

Check the pod's age first (`kubectl -n needle get pods`) and use `--out` to
track how results change, but the hour-long embargo above no longer applies to
an instance that restored its snapshots - `needle_dht_accelerated_ready` at `1`
with both `*_snapshot_restored_peers` gauges non-zero is the thing to confirm.

### Capacity: four needle instances per box

`routing-compare.sh` shows the boxes answer correctly; it says nothing about
load. Two scripts measure that:

```bash
./scripts/routing-load.sh                    # closed loop, run from anywhere
./scripts/routing-rate-test.sh --url-base https://route-chic-1.ipni.io \
    --rates 200,400,600,850 --stage-seconds 30 --workload fixtures
```

`routing-load.sh` holds N requests in flight, so its throughput is
`concurrency / latency` and a slow link caps the answer. `routing-rate-test.sh`
drives a fixed **arrival rate** instead, so a box that cannot keep up shows
growing latency rather than quietly lower throughput, and it samples needle's
own counters (CPU, address-book hit rate, rejected lookups, open FDs) around
every stage. **Run it on the box** (`ansible <box> -m script -a ...`): from a
workstation, the round trip and the client's own thread pool become the limit
long before the box does. **And give it enough `--workers`**: the default
(rate x 4, capped at 2048) cannot hold 850+ req/s in flight when each request
takes seconds, so the client silently becomes the ceiling. The 2026-09-16
numbers below marked "client-bound" were measured that way and are too low;
re-measured with `--workers 12288` the same boxes went 50% higher.

**Each box runs FOUR needle instances** (`needle`, `needle-b`, `needle-c`,
`needle-d`) on 8190-8193 (API, loopback) and 4004-4007 (libp2p), with Envoy
round-robining across them. Each is a separate process with its own PeerID,
concurrency budget and connection pool. Measured on sing-1, 2026-09-16, warm,
fixture mix through Cloudflare, zero HTTP errors at every stage:

| Target | 1 instance | 2 instances | 4 instances | 4 instances (final) |
|--------|-----------|-------------|-------------|---------------------|
| 200/s | 182/s, p50 2208ms | 194/s, p50 317ms | 198/s, p50 190ms | _measured 2026-09-18_ |
| 400/s | 352/s, p50 5014ms | 361/s, p50 2154ms | 389/s, p50 217ms | _measured 2026-09-18_ |
| 600/s | not reached | 530/s, p50 4489ms | 574/s, p50 467ms | _measured 2026-09-18_ |
| 850/s | not reached | not reached | 775/s, p50 1964ms | _measured 2026-09-18_ |
| 1000/s | - | - | **894/s**, p50 3044ms | _measured 2026-09-18_ |

The final column is `v0.16.0-ipni.1` with every feature on, taken from the
sing-1 column of the fleet run below rather than re-run on its own; 1 and 2
instances were not re-measured, since the instance count is not what changed.

**Why it works.** A single instance was throwing away 23,156 background
FindPeer lookups per 30s stage at 400 req/s - its in-process concurrency budget
was full - and its p50 sat at the 5s `timeoutPerOp` wall. Four instances reject
none. Requests also queue behind slow DHT rounds *per process*, so spreading
them across four processes cuts latency even where no counter shows saturation:
sing-1 x4 answers at p50 217ms at 400 req/s where single-instance chic-1, a box
much closer to the DHT's centre of mass, takes 1093ms at the same rate and the
same worker count. (chic-1's 64ms at 400 req/s in the superseded table was a
client-bound run: too few workers, so the box was never offered that load.)

Four instances cost 18.2 of 32 cores and 5.5 of 123 GiB at 894 req/s. The
reservation is unchanged: 6 CPU and 20 GiB requested each, 24 CPU and 80 GiB
per box, exactly what the single instance reserved.

**The other two boxes, one instance each, re-measured 2026-09-16 with enough
client workers** - the state they were in before the rollout:

| Target | lith-1 | chic-1 |
|--------|--------|--------|
| 850/s | 767/s, p50 3174ms | 781/s, p50 2105ms |
| 1000/s | 890/s, p50 4078ms | 904/s, p50 2432ms |
| 1200/s | not reached | **1111/s**, p50 2825ms, 11% 429s |

Both reject zero lookups at every rate, so the FindPeer cap that bound sing-1
never binds here. chic-1's limit is **our own rate limiter** - the 429s are
Envoy's 1000 req/s lookup bucket, which these runs are what turned from a
starting guess into a measured setting (see `envoy.yaml.j2`, and item 2 below).
lith-1's is latency: p50 4078ms at 890/s, heading for the 5s wall.

### The fleet, four instances everywhere

All three boxes driven **at the same time**, 2026-09-16, each from its own box
against its own hostname through Cloudflare, after 75 minutes of warm-up at
60 req/s; 30s stages, `--workers 12288`, fixture mix:

| Target/box | sing-1 | lith-1 | chic-1 | fleet |
|-----------|--------|--------|--------|-------|
| 200/s | 198.8/s, p50 192ms | 199.3/s, p50 125ms | 199.0/s, p50 155ms | 597/s |
| 400/s | 389.6/s, p50 218ms | 398.5/s, p50 123ms | 397.9/s, p50 132ms | 1186/s |
| 600/s | 574.9/s, p50 464ms | 597.2/s, p50 118ms | 597.7/s, p50 124ms | 1770/s |
| 850/s | 770.7/s, p50 2044ms | 847.1/s, p50 116ms | 842.0/s, p50 138ms | 2460/s |
| 1000/s | 895.5/s, p50 3180ms | 995.1/s, p50 120ms | 982.5/s, p50 160ms | **2873/s** |

Zero HTTP errors anywhere, zero rejected lookups on all twelve instances, no
pod restarts. **2873 req/s is 6.8x the 424 req/s that 1.1B requests/month
implies**, and every box was still inside the 1000 req/s rate limit.

**The same run on `v0.16.0-ipni.1`**, every feature on, under the conditions
above with one difference: no warm-up wait, because with the snapshots restored
none is needed. p95 is recorded this time; the 2026-09-16 rows above have p50
only.

| Target/box | sing-1 | lith-1 | chic-1 | fleet |
|-----------|--------|--------|--------|-------|
| 200/s | _measured 2026-09-18_ | | | |
| 400/s | _measured 2026-09-18_ | | | |
| 600/s | _measured 2026-09-18_ | | | |
| 850/s | _measured 2026-09-18_ | | | |
| 1000/s | _measured 2026-09-18_ | | | |

**Continuity with the profiling series.** One point on the final build under the
conditions the September profiling runs used - sing-1, direct to `127.0.0.1:8190`
rather than through Cloudflare, the cid.contact replay fixture, 350 req/s for
60s with `--workers 4096`:

| Build | p50 | p95 | providers over 4.5s | peers over 4.5s |
|-------|-----|-----|---------------------|-----------------|
| v0.16.0-ipni.1 | _measured 2026-09-18_ | | | |

**Four instances helped the two "healthy" boxes most of all.** Compare the
single-instance table above at the same rate: lith-1 went from p50 4078ms to
**120ms** at ~1000 req/s, chic-1 from 2432ms to **160ms** - a 20-30x latency
drop on boxes whose FindPeer counters never showed saturation. Rejected-lookup
counters catch only one kind of contention; requests also queue behind slow DHT
rounds per process, and that does not show up in any counter until you spread
the load across processes. Anyone reasoning from "nothing is rejected, so there
is nothing to gain" (as the first pass here did) will get this wrong.

**sing-1 is still the outlier, in latency only.** It meets 895/s but at p50
3180ms where the others are at ~120-160ms, and its instances hold a 61-67%
address-book hit rate against 66-72% and 67-72%. That is the DHT-distance
penalty: it costs tail latency at high rates, not capacity.

**Watch chic-1's tail.** Its p95 degrades at the top of the ladder (1427ms at
850/s, 2739ms at 1000/s, p99 at the 5s wall) while lith-1 holds p95 at 283ms,
and its needle CPU was the highest of the three (~190s per 30s stage). Nothing
failed, but it is the first box that would.

For scale, 1.1B requests/month is ~424 req/s across the fleet, or ~141 req/s
per box at average load and roughly 280-420 at peak - comfortably inside what
every box now does.

**What limits a box.** Not CPU: a single instance used 3.4 of 32 cores at
200 req/s and 6.6 at 400, and four together use 18.2 of 32 at 894 req/s - the
ceiling arrived nowhere near either. Not errors, and since the move to four
instances not the FindPeer cap either. It is **DHT round-trip distance**. A lookup whose provider
records arrive without addresses needs a FindPeer walk, several sequential hops
each costing a round trip, and every operation inside the accelerated client is
capped at 5s (`timeoutPerOp` in go-libp2p-kad-dht `fullrt/dht.go`, not exposed
by needle - it is why p95 pins at almost exactly 5000ms under load). Walks
that hit the cap return records without addresses, so fewer addresses are
cached, so more walks are needed: the further a box sits from the DHT's centre
of mass, the worse the loop. sing-1 pays it hardest - cold lookups take 594ms
against chic-1's 303ms, and its address-book hit rate settles at 57-69% against
chic-1's 76-82%, on identical hardware and identical configuration.

**The 5s cap costs results, on every box.** Running sing-1 on
`NEEDLE_DHT=standard` for one comparison (2026-09-16) showed what the
accelerated client drops: on sparse DHT content a full iterative walk found 45,
18, 16 and 17 providers where the accelerated boxes returned 38, 14, 14 and 12.
Well-provided content is unaffected - every box hits `NEEDLE_RECORDS_LIMIT`
either way - so the loss is invisible except on exactly the content that has
few providers to begin with. This is the strongest argument for exposing
`fullrt`'s `timeoutPerOp`: a value between 5s and 25s would likely recover most
of that completeness without the 25s latency cliff that made `standard`
unusable.

**Superseded (2026-09-16): sing-1 no longer runs at half the throughput.** With
four instances everywhere it reaches 895 req/s against lith-1's 995 and chic-1's
982 - within 10% of both, where it used to be at half. What remains is a
**latency** gap, and four instances made it more visible rather than less: in
the fleet run sing-1 held p50 218ms at 400 req/s and 3180ms at 1000 req/s, while
the other two stayed at 116-160ms across the whole ladder. Its address-book hit
rate is 61-67% against their 66-72%. So the DHT-distance penalty is real,
bounded, and now the only thing separating the boxes. The geo-routing notes
below still stand on their own merits:

- **Geo-routing does not exist yet.** There are three separate hostnames, each
  a proxied A record to one box, and nothing steers a client to the nearest.
  It needs a shared name behind a Cloudflare Load Balancer (which would also
  give the failover these single-origin hostnames lack).
- **Capacity is no longer the argument for it.** If Asia-Pacific is ~20% of
  1.1B/month, that is ~85 req/s average and perhaps 130-210 at a regional peak.
  Single-instance sing-1 was at p50 2208ms in that range; with four instances
  it is at p50 190ms at 200 req/s. Geo-routing is now worth doing for
  client-side round-trip time and for failover, not to keep sing-1 standing up.
- **Nearest may not be fastest.** sing-1's distance from the DHT still costs it
  on the server side - cold lookups take 594ms against chic-1's 303ms, and its
  address-book hit rate settles lower (71% against 81% under load). A
  trans-Pacific round trip to chic-1 may still beat that for an Asian client.
  Latency-based steering is worth measuring against pure geo steering before
  the policy is fixed.

**Expanding a box's capacity**, in order of leverage:

1. **More instances per box** - done, four each; see the table above. The
   constraint was lookups in flight per process, not the hardware.
2. **Not the Envoy lookup rate limit.** chic-1 is capped by it (1111 req/s
   with it raised), but 1000/s is where latency stops being acceptable anyway:
   p50 is 2432-4078ms across the fleet at that rate, p95 pinned at 5s. It sits
   at ~2.4x the whole fleet's average load on a single box and survives losing
   a box, so it stays. Re-measure if geo-routing concentrates a region.
3. **Add boxes.** Throughput scales with boxes. A second Asia-Pacific box, or
   steering that region to a faster box, both work.
4. **Upstream asks.** Exposing `fullrt`'s `timeoutPerOp`, and persisting the
   address book across restarts, would respectively bound the tail and remove
   the hour of warm-up a restart now costs.

**What has already been tried:**

- **Kept: four instances per box** (2026-09-16). See the table above. Rejected
  along the way: raising `NEEDLE_CACHED_ADDR_BOOK_MAX_CONCURRENT_FIND_PEERS`
  again. It bounds *background* address-book fills, not the foreground lookup
  path; the earlier 512 -> 2048 raise cut CPU but never moved the ceiling, and
  there was no reason to expect a third raise to differ.

- **Kept:** `NEEDLE_RECORDS_LIMIT` 100 -> 50 (all boxes). Measured on sing-1
  at 25: p50 halved at 200 req/s (2208ms -> 1180ms) and response bytes fell
  ~70%; warm-up was quicker at every checkpoint. But needle's CPU (100s per
  30s stage), its p95 (5018ms) and its ceiling (~355 req/s) did not move, so
  the gain is in building and shipping the response, **not** in fewer provider
  lookups as expected - the tail is DHT walks, and they happen whatever we
  return. 50 trades half that measured gain for half the loss in completeness;
  the spec recommends 100. Bandwidth was never the constraint here, so the
  ~70% saving is incidental.
- **Kept:** `NEEDLE_CACHED_ADDR_BOOK_MAX_CONCURRENT_FIND_PEERS` 512 -> 2048.
  At 200 req/s sing-1 was rejecting 7,809 background FindPeer lookups per 30s
  while using 5.5 of 32 cores - the cap, not the box, was the limit. Raising it
  removed the rejections and cut CPU about 2.3x. Inert on chic-1, which never
  reached the old cap.
- **Rejected:** `NEEDLE_DHT=standard` on sing-1. It answered *more*
  completely - more providers on 7 of 28 fixtures - but many requests then ran
  needle's full 25s `routing-timeout` where the accelerated boxes answer in
  0.1-0.5s. At that latency a public endpoint holds connections and goroutines
  open until they time out, so throughput would fall below the ~355 req/s
  sing-1 already manages. `NEEDLE_DHT=disabled` (cid.contact only) is ruled
  out by requirement: these endpoints must serve DHT-only content.
- **Reverted:** connection manager 1000/8000 with a 96h address TTL. It doubled
  needle's CPU (2.7 -> 5.5 cores at 200 req/s) and made p50 about 1.5x worse
  for a marginal hit-rate change. More retained connections cost more to
  maintain than the dials they saved.

## Bootstrap nodes: bootstrap.ipni.io

Each box runs public IPFS/libp2p **bootstrap peers**: kubo nodes that new
peers dial to join the network. Each is a DHT server with no content exchange.

```bash
ansible-playbook bootstrap.yml                 # all three boxes, one at a time (also checks peering)
ansible-playbook bootstrap.yml -l chic-1       # one box
ansible-playbook bootstrap.yml --check --diff  # dry run
```

They hold four of the legacy **`bootstrap.libp2p.io`** identities, the RSA
(`Qm...`) PeerIDs every kubo ships in its default bootstrap list, handed over
as Shipyard winds down. Keeping the PeerIDs is what keeps those hardcoded
entries working.

| Box    | Instance      | PeerID                                           | Legacy name                | Name                       |
|--------|---------------|--------------------------------------------------|----------------------------|----------------------------|
| sing-1 | `bootstrap`   | `QmcZf59bWwK5XFi76CZX8cbJ4BhTzzA3gU1ZjYZcYW3dwt` | `sg1.bootstrap.libp2p.io`  | sing-1.bootstrap.ipni.io   |
| lith-1 | `bootstrap`   | `QmbLHAnMoJPWSCR5Zhtx6BHJX9KiKNN6tpvbUcqanj75Nb` | `am6.bootstrap.libp2p.io`  | lith-1.bootstrap.ipni.io   |
| chic-1 | `bootstrap`   | `QmQCU2EcMqAqQPR2i9bChDtGNJchTbq5TbXJJ16u19uLTa` | `ny5.bootstrap.libp2p.io`  | chic-1.bootstrap.ipni.io   |
| chic-1 | `bootstrap-b` | `QmNnooDu7bfjPFoTZYxMNLWUQJyrVwtbZg5gBMjTezGAJN` | `sv15.bootstrap.libp2p.io` | chic-1-b.bootstrap.ipni.io |

Clients use `/dnsaddr/bootstrap.ipni.io/p2p/<PeerID>`, one entry per instance,
or the legacy `/dnsaddr/bootstrap.libp2p.io/p2p/<PeerID>` (`dns-libp2p.txt`).
The fifth legacy identity, `va1` (`12D3KooWKnDd...`, Ed25519), is not deployed.
Until 2026-09-29 each box ran its own Ed25519 identity; those keys are in the
vault backup taken by the import (see "Changing an identity").

### Instances

`bootstrap_instance_table` (`group_vars/ipfs_nodes/main.yml`) holds every
instance's ports, and `bootstrap_instances` is each box's list: `bootstrap` on
every box, plus `bootstrap_extra_instances` from `host_vars/<box>/bootstrap.yml`.
The role, its manifests (`k8s/bootstrap*/*.j2`), the peering check, the content
role and `bootstrap-dns.py` all read that one table.

| Instance      | Namespace     | libp2p tcp+udp | /ws (loopback) | API (loopback) | WSS  | WSS Envoy admin | uid   | Host suffix |
|---------------|---------------|----------------|----------------|----------------|------|-----------------|-------|-------------|
| `bootstrap`   | `bootstrap`   | 4001           | 4002           | 5011           | 4443 | 9902            | 10002 | (none)      |
| `bootstrap-b` | `bootstrap-b` | 4011           | 4012           | 5012           | 4453 | 9903            | 10004 | `-b`        |

Each instance has its own namespace (Deployments `bootstrap` and
`bootstrap-wss`, `kubo-repo` PVC, `kubo-config` Secret, certificate), its own
ufw block and key (`vault_<name, - as _>_privkey` and `_api_token`). A new
instance is a table row, reserved ports in `net.ipv4.ip_local_reserved_ports`,
and an entry in the box's `bootstrap_extra_instances`.

**Same-box instances do not peer with each other.** The loopback firewall rule
(see "Browser clients (WSS)") stops kubo opening new loopback connections, and
traffic to the box's own public IP goes over `lo`, so a sibling is unreachable.
Each instance is peered with, and bootstraps from, every instance on the *other*
boxes; the peering check expects exactly that.

**Why kubo, pinned.** Four of the official `bootstrap.libp2p.io` nodes run
kubo, verified by identify: `kubo/0.43.0/.../bootstrap.libp2p.io`. It is the
only option with TCP, QUIC, WebTransport and WebRTC-direct *and* real
connection/resource limits, which matters on a box it shares. **Shipyard ends
its IPFS work on 2026-09-30**
([announcement](https://ipshipyard.com/blog/2026-the-end-of-ipfs-at-shipyard/)):
kubo loses its maintainers, and the official bootstrap nodes and
`delegated-ipfs.dev` lose their operator. So the image is pinned by digest
(v0.43.2), upgrades are deliberate, and nothing depends on Shipyard-run services
(autoconf is off, AutoTLS is off).

**The identity is permanent.** A PeerID is published in DNS and hardcoded by
clients; if it changed, every bootstrap address would break.

- **Key:** stored only in `host_vars/<box>/vault.yml`: `vault_bootstrap_privkey`
  for the primary, `vault_bootstrap_b_privkey` for `bootstrap-b`. For a new
  box, `scripts/new-bootstrap-identity.sh <box>` generates an Ed25519 key and
  writes both files, and it refuses to replace an existing identity.
- **PeerID:** public, in `host_vars/<box>/bootstrap.yml` (`bootstrap_peer_id`,
  and `peer_id` of each `bootstrap_extra_instances` entry).
- **Preflight:** before touching a box, the role derives each instance's PeerID
  from its vaulted key (`scripts/libp2p_identity.py`, no kubo needed; Ed25519,
  and RSA of at least 2048 bits for the legacy identities) and fails on a
  mismatch. A typo is caught before DNS or a node ever uses it.
- **Config:** Ansible builds each instance's full kubo config from
  `roles/bootstrap/files/kubo-config.json` (committed, no secrets), plus the
  instance's identity and ports, the bootstrap list and peering. The result is
  a Secret.
- **Init container, on every start:** `ipfs init` on the first start (the only
  way kubo accepts a private key). Afterwards, `ipfs repo migrate` then
  `ipfs config replace` with a key-less copy (kubo refuses a replace that
  contains a key). **It then refuses to start if the repo's PeerID is not the
  expected one.**
- **Configs are fed on stdin.** Secret files are symlinks, and kubo reads a
  symlinked file argument as the link target text
  (`invalid character '.' looking for beginning of value`).
- **The image entrypoint is bypassed.** On first init it binds the
  unauthenticated RPC API to `0.0.0.0`, which with `hostNetwork` would be public.

**Configuration** (`server` and `autoconf-off` profiles, plus):

- `Routing.Type=dhtserver`;
- Bitswap off and providing off, so no content is stored;
- AutoNAT service off and relay service on, matching the official nodes;
- AutoTLS off;
- listens on its swarm port, 4001 for the primary (TCP, QUIC, WebTransport,
  WebRTC-direct), and on its loopback /ws port, 4002, for WSS (see "Browser
  clients (WSS)");
- API on `127.0.0.1:5011` (primary) only, no gateway, and **token-protected**
  (`API.Authorizations`, per-instance `vault_bootstrap_api_token`). With
  `hostNetwork`, loopback is shared with every host process and the other
  host-network pods, so loopback alone did not protect the admin RPC. Verified:
  without the token, `/api/v0` returns 403, including from inside needle's
  container. kubo does not guard `/debug/metrics` and `/debug/pprof` with it;
- connection manager 4000/8000 (a bootstrapper's job is to accept peers),
  resource manager 8 GiB;
- agent suffix `bootstrap.ipni.io`.

The server profile keeps k3s `10.42/10.43` and other non-public addresses out of
what the node announces. Each instance permanently peers with every instance on
the other boxes and also dials what is left of kubo's default public bootstrap
list (pinned in `roles/bootstrap/defaults/main.yml`, without the
`bootstrap.libp2p.io` identities that are now ours; review it after 2026-09-30).

**Runtime.**

- `hostNetwork`, `Recreate`, runs as its instance's uid (10002, 10004; no host account), read-only root
  filesystem.
- Repo on a 20 GiB local-path volume (DHT records, peerstore; no blocks).
- 500m CPU / 2 GiB requested, 4 CPU / 16 GiB limit. Requests follow observed use
  (15–43m CPU, 150–260 MiB, 900–1,800 peers soon after deploy), so the
  reservation is not taken from the content node.
- Startup and readiness exec `ipfs diag healthy` with the API token. Liveness is
  a plain TCP check on the API port, so a busy node cannot throttle its own probe into a
  restart.
- Each instance's swarm port (tcp+udp) and WSS port are open in ufw, and all of
  its ports in the table above are reserved from the ephemeral range.

**Upgrading kubo.** Change the digest in `k8s/bootstrap/kustomization.yaml`. The
init container runs `ipfs repo migrate` before anything opens the repo, so a
version bump migrates instead of crash-looping. This was verified by upgrading a
repo created by kubo v0.36.0 (repo 16 → 18). Before upgrading:

- **Confirm the migration is built into the new binary.** The log says
  "Running embedded migration". Other migrations are downloaded from
  `dist.ipfs.tech`, which Shipyard operates.
- **Rolling back needs the new binary.** Run
  `ipfs repo migrate --to=<old repo version> --allow-downgrade` with the NEW
  image *before* switching back; an old kubo refuses a newer repo.

**Verification** after every deploy:

- the running node has the expected PeerID;
- its agent is `.../bootstrap.ipni.io`;
- (before deploy) the vaulted key derives the published PeerID;
- it speaks Kademlia but not Bitswap;
- it advertises its public IP and no k3s or loopback addresses;
- it announces the wss address, and its WSS port presents a certificate that
  verifies for `<host>.bootstrap.ipni.io` (checked from the controller);
- once all boxes run, each instance is connected to every instance on the
  other boxes.

### Changing an identity (reset and rollback)

kubo takes its identity only at `ipfs init`, and the init container refuses a
repo holding another PeerID, so a changed identity needs an **empty repo**.
Before it updates an instance's Secret, the role reads the PeerID the instance
is running; if that differs from the vaulted one (or nothing is running, as on
a first deploy), it stops with *run with -e bootstrap_reset_repo=true*. With the
flag it deletes that instance's `bootstrap` Deployment, waits for the pod to go,
deletes its `kubo-repo` PVC (local-path: the DHT records and peerstore go with
it), and the apply recreates both.

The legacy identities were imported with
`scripts/import-bootstrap-identities.py bootstrap-keys.txt` (`--dry-run` first).
The keys file is gitignored; the script refuses a file git does not ignore,
matches each key to its instance by the PeerID it derives, prints only PeerIDs
and key types, and aborts before writing anything if a key is off. It first
copies every box's encrypted `vault.yml` and `bootstrap.yml` to
`~/ipni-vault-backup/<UTC timestamp>/<box>/`, then writes all boxes or none and
round-trips every vault. Put the new vaults and that backup in the operators'
secret store.

```bash
ansible-playbook site.yml --tags common               # reserved ports for new instances
ansible-playbook bootstrap.yml --check --diff
ansible-playbook bootstrap.yml -e bootstrap_reset_repo=true   # one box at a time
ansible-playbook bootstrap.yml                        # must change nothing; checks peering
```

**Rollback** to the previous identities: copy `vault.yml` and `bootstrap.yml`
back from the backup into `host_vars/<box>/` (and restore `dns.txt` to match),
then run `ansible-playbook bootstrap.yml -e bootstrap_reset_repo=true`. An extra
instance the old files do not list keeps running until its namespace is deleted
(`k3s kubectl delete namespace bootstrap-b`).

### DNS records (`ipni.io` zone, all **DNS only / grey cloud**)

**`dns.txt` is the source of truth.** It is a Cloudflare-importable BIND file,
generated from the inventory, `bootstrap_instance_table` and
`host_vars/<box>/bootstrap.yml`:

```bash
./scripts/bootstrap-dns.py > dns.txt                     # then DNS > Records > Import (proxying unchecked)
./scripts/bootstrap-dns.py --libp2p > dns-libp2p.txt     # the bootstrap.libp2p.io zone
```

Do not edit either by hand. Import `dns.txt` after an identity change has been
rolled out: until then the live records name the old PeerIDs, and `content.yml`
(whose kubo bootstraps from `/dnsaddr/bootstrap.ipni.io/p2p/<PeerID>`) should
wait for it. A fresh kubo client bootstraps to every instance from the name
alone.

`dns-libp2p.txt` is for whoever holds the `libp2p.io` zone: each legacy name
(`_dnsaddr.sg1.bootstrap.libp2p.io`, ...) points straight at our instance's
`/dns4/<host>.bootstrap.ipni.io` addresses, and the shared
`_dnsaddr.bootstrap.libp2p.io` lists the four legacy identities as before. A client
that has never seen these nodes must *resolve* them, so the A records must stay
unproxied: Cloudflare cannot proxy raw libp2p TCP/UDP.

The layout mirrors `bootstrap.libp2p.io`:

- **A shared name** listing each node.
- **Per-instance names** (`chic-1`, `chic-1-b`, ...) holding its addresses, so
  one instance can be drained by editing only its records.
- **`/dns4` instead of literal IPs,** which keeps each record set small.
- **No WebTransport/WebRTC certhash addresses in DNS.** The certhashes rotate.

**Who can bootstrap from this name.** TCP and QUIC clients (kubo, go-libp2p,
rust-libp2p, Node.js) use the `/tcp` and `/quic-v1` addresses. Browsers use the
`/tcp/4443/wss` address (see "Browser clients (WSS)"). WebTransport and
WebRTC-direct certhash addresses are not in DNS: browsers learn them through
identify after connecting.

### Browser clients (WSS)

Browsers cannot dial raw TCP or QUIC, and may only open WebSockets to a
certificate they trust. Each bootstrapper therefore also listens on
**`/dns4/<box>.bootstrap.ipni.io/tcp/4443/wss`** (`chic-1-b` on 4453), published in its
`_dnsaddr` records, so `/dnsaddr/bootstrap.ipni.io/p2p/<PeerID>` works in
js-libp2p and Helia too.

```
browser --wss--> :4443 Envoy (TLS, Let's Encrypt) --ws--> 127.0.0.1:4002 kubo
```

- **Why a proxy.** Kubo cannot serve its own certificate on a `/ws` listener;
  its only TLS WebSocket option is AutoTLS, which uses Shipyard's
  `libp2p.direct` service. Envoy (`k8s/bootstrap-wss`, a separate Deployment,
  so proxy changes do not restart kubo) terminates TLS and passes the bytes
  through as plain TCP. Kubo ignores HTTP headers, so an HTTP-aware proxy would
  only add timeouts that cut long-lived connections.
- **Why 4443, not 443.** 443 is the routing origin, open to Cloudflare only.
  4443 is not on the browsers' blocked-port list.
- **Certificates.** cert-manager (`k8s/cert-manager`, the pinned v1.21.2
  release manifest) gets a Let's Encrypt certificate per instance through a
  **DNS-01** challenge, using a Cloudflare API token (`vault_cloudflare_dns_token`,
  Zone:DNS:Edit + Zone:Zone:Read on `ipni.io`). HTTP-01 is not possible: 80 is
  closed and 443 is Cloudflare-only. Renewal is automatic at two-thirds of the
  lifetime. Envoy loads the certificate through file-based SDS and picks up a
  renewed Secret without a restart (never mount it with `subPath`).
- **Staging.** `-e bootstrap_wss_issuer=letsencrypt-staging` issues from Let's
  Encrypt staging to debug issuance without spending production limits
  (5 certificates per name per week). Staging certificates are not trusted by
  browsers, so the wss address is then **not announced**. Do not delete and
  recreate the Certificate or its Secret repeatedly.
- **Rollout order.** The role waits until the certificate is issued by the
  selected issuer before deploying Envoy: an Envoy started without the Secret
  resets every handshake until the next renewal.

**Kubo changes** (on top of the server profile):

- a `/ip4/127.0.0.1/tcp/4002/ws` listener, and the public wss address in
  `Addresses.AppendAnnounce`;
- `/ip4/127.0.0.0/ipcidr/8` **removed from `Swarm.AddrFilters`** (the proxy
  connects from 127.0.0.1, and the filter would reject it) but **kept in
  `Addresses.NoAnnounce`**, so no loopback address is published. Do not
  re-apply the `server` profile; it adds the filter back;
- `Swarm.RelayService.MaxReservationsPerIP` raised from 8 to 128: every WSS
  client is 127.0.0.1 to kubo, so the default would be a limit for all browsers
  combined.

**Firewall** (`/etc/ufw/before.rules`, managed block):

- each instance's WSS port (4443, 4453) is open; its /ws port (4002, 4012) is
  loopback only. Every instance has its own block, uid and ports.
- **At most 64 concurrent WSS connections per client IP.** Kubo exempts
  loopback from its per-IP connection limits, so behind the proxy this is the
  only per-client cap. Client addresses are in Envoy's access log.
- **Kubo (its instance's uid) may not open new loopback connections** except to its RPC
  API. Removing the loopback filter also let kubo *dial* loopback, and a WSS
  client (a loopback peer to kubo) could hand it 127.0.0.1 addresses to probe
  the k3s API, kubelet, needle and Envoy admin ports. Replies to the proxy's
  connections are unaffected.

**Testing like a browser.** `scripts/wss-check` dials with js-libp2p, WebSockets
only, and prints what identify returns:

```bash
cd scripts/wss-check && npm ci
node node.mjs    /dnsaddr/bootstrap.ipni.io/p2p/<PeerID>   # Node, browser connection gater
node browser.mjs /dnsaddr/bootstrap.ipni.io/p2p/<PeerID>   # headless Chrome ($CHROME)
```

### Keys at rest

- **k3s Secret encryption is enabled** (AES-CBC, k3s's documented provider for
  this procedure). It covers the `kubo-config` Secrets (each instance's permanent key
  and API token), the Envoy TLS secrets and the Cloudflare DNS token. The key lives in
  `/var/lib/rancher/k3s/server/cred/encryption-config.json` on the same disk, so
  this protects datastore copies and backups, not a compromised root.
- **Existing clusters follow k3s's documented order** (`roles/k3s`). An
  interrupted run resumes instead of repeating a step:
  1. `secrets-encrypt enable`;
  2. add `secrets-encryption: true` and restart;
  3. confirm stage `start`;
  4. `rotate-keys`, then restart.

  The reverse order (flag first) is a known way to break it
  ([k3s#14596](https://github.com/k3s-io/k3s/issues/14596)).
- **Verified in the datastore itself, not just the status line.** The role reads
  kine's SQLite table and requires every Secret's current row to be ciphertext
  in **both** `value` and `old_value`. kine copies the previous value into
  `old_value` on every write, so right after rotate-keys each row still carried
  its plaintext there. Re-applying unchanged Secrets does not fix that (the API
  server skips identical writes), so the role annotates every Secret to force a
  real write.
- **Older revisions** still held plaintext right after enabling (8–11 per box).
  kine compacts revisions older than its newest 1,000, and k3s VACUUMs the file
  at startup, so they go after compaction plus a restart. Done on all three
  boxes (2026-09-15): 0 plaintext revisions, and no private-key or token text
  anywhere in `state.db` or its WAL. The same search finds them in a
  pre-encryption backup. The role reports the remaining count.
- **Backups taken before encryption** (`/var/lib/rancher/k3s-backups/*`, root
  only) contain the Secrets in plaintext. They are the rollback points for the
  k3s upgrade. Delete them once rollback is no longer needed.
- **Repo directory permissions.** local-path creates volume directories as
  `2777`, but its parent `/data/local-path-provisioner` is `0700 root`, so no
  other local user can reach them. Verified as `nobody`: listing, creating and
  deleting are all denied. Keep that parent `0700` (the storage role sets it).

## Content cluster node

Each box runs a kubo node plus an **ipfs-cluster** peer that host the IPFS
Project website content and documentation. The three peers form **one** CRDT
cluster (the only state shared across the three otherwise independent k3s
clusters), so a pin added on any box is pinned on every box.

```bash
ansible-playbook content.yml                  # all three boxes: deploy, pin, wait for PINNED everywhere
ansible-playbook content.yml -l chic-1        # one box (pins, reports status without waiting)
ansible-playbook content.yml --check --diff   # dry run: reads DNSLink and the pinset, fetches and pins nothing
./scripts/content-pinset.sh chic-1            # the cluster's pins and status beside pinset.yml
```

| Box    | ipfs-cluster PeerID                                    | kubo PeerID                                            |
|--------|--------------------------------------------------------|--------------------------------------------------------|
| sing-1 | `12D3KooWNzxaQEZCCw7c9RANwUieUbp9em6No7KrT45L3FLbAcsZ` | `12D3KooWDkwTCdWYVxnZCq6VYWsNjAGakCrqm7Zx3G2RSTR6dbsj` |
| lith-1 | `12D3KooWQSgVevfuy33SToBfYoCexqvvhgqYp8oGZ8r3CAesguRo` | `12D3KooWRcTH1HzbFt7UCSVaYScStt5wPr4bJo3aXHuvqPk6Gmgr` |
| chic-1 | `12D3KooWQ7PRw91uNk6e27NCym8CK1v39muL8omoDJzVsub3qZbV` | `12D3KooWKWfhxDGhs7DBgiqGmhCaj4SBoSbeEN2skHLbFsLZJCVS` |

**Images.** kubo and ipfs-cluster are pinned by digest in
`roles/content/defaults/main.yml` (`content_kubo_image`,
`content_cluster_image`). A box can set its own in `host_vars/<box>/content.yml`
to run a canary while the others stay on the release; deploy it with
`-l <box>`. A bootstrapper instance can do the same with `kubo_image` in its
`bootstrap_extra_instances` entry. kubo is ipfs/kubo v0.43.2, which fixes the
inbound-slot leak (see the comment in `roles/content/defaults/main.yml`); the
bootstrappers run the same image.

**Ports.**

| Port | Listener | Exposure |
|------|----------|----------|
| 4101 tcp+udp | kubo libp2p (TCP, QUIC, WebTransport, WebRTC-direct) | public |
| 5021 | kubo RPC API | loopback |
| 8888 | ipfs-cluster Prometheus metrics (scraped through ipni/infra's metrics proxy) | loopback |
| 9094 | ipfs-cluster REST API | loopback |
| 9095 | ipfs-cluster IPFS proxy | loopback |
| 9096 tcp | ipfs-cluster swarm | the other two boxes only (ufw), and the cluster secret |
| 9097 | ipfs-cluster Pinning Service API | loopback, credentials required |
| 9443 tcp | Envoy TLS in front of 9097 (`k8s/content-pin`) | public, credentials required |
| 9904 | that Envoy's admin | loopback |

All of them are reserved from the ephemeral range.

### Remote pinning: pin.ipni.io

Named users can pin to the cluster with kubo's standard remote pinning
(the IPFS Pinning Service API), at **`https://pin.ipni.io:9443`**:

```bash
ipfs pin remote service add ipni https://pin.ipni.io:9443 <token>
ipfs pin remote add --service=ipni --name=<name> <cid>
ipfs pin remote ls --service=ipni --status=queued,pinning,pinned,failed
```

- **Every box serves it,** under one name with an A record per box, so a client
  falls through to the next box if one is down. A pin added on any box is
  pinned on all three (replication `-1`/`-1`, as for the pinset).
- **ipfs-cluster does the authentication.** Its Pinning Service API listens on
  loopback 9097, and Envoy only adds TLS (a Let's Encrypt certificate per box
  through cert-manager and `vault_cloudflare_dns_token`, like the
  bootstrappers' WSS). With an empty user list ipfs-cluster would serve the API
  **unauthenticated**, so the role refuses to deploy without at least one user,
  and checks from the controller that an anonymous request gets 401 and the
  first user gets 200.
- **Users** are `vault_content_pin_users` in the group vault (name: password):

  ```bash
  ./scripts/content-pin-user.py add <user>      # generates a password into the vault
  ansible-playbook content.yml                  # one box at a time; restarts each content node once
  ./scripts/content-pin-user.py token <user>    # the bearer token to give them
  ./scripts/content-pin-user.py remove <user>   # then content.yml again: their tokens stop working
  ```

  A token is a JWT signed with the user's password. It does not expire, and it
  stops working once the user is removed (verified against ipfs-cluster 1.1.6).
- **Users can only add and read pins.** ipfs-cluster does not separate users:
  through its API any of them could delete or replace *any* pin, the project's
  pinset included (verified: a user's token deleted another pin). So Envoy
  passes only `POST /pins`, `POST /token` and `GET`, and answers everything else
  with 403, including `DELETE /pins/<id>` and `POST /pins/<id>` (a replace,
  which unpins the old CID). `ipfs pin remote rm` therefore fails for users;
  the operators remove pins with `ipfs-cluster-ctl pin rm <cid>` on a box. Every
  deploy checks that a DELETE is refused.
- **Nothing limits the size of a pin.** Every pin lands on every box, and the
  content volume is bounded only by what is pinned (see "Size before pinning"
  below), so one large pin can fill it on all three boxes. Give access only to
  people trusted with that. Their pins are not in `pinset.yml`: `content.yml`
  never unpins them, lists them under its untracked pins, and does not wait
  for them.
- **DNS:** `pin.ipni.io` needs an A record per box, **DNS only** (grey cloud):
  Cloudflare cannot proxy port 9443.
- **Certificates:** each box issues its own for the same name, so a deploy that
  re-issues all three spends three of Let's Encrypt's five duplicate
  certificates per week. `-e content_pin_issuer=letsencrypt-staging` debugs
  issuance without spending them (clients will not trust the result).

**Pinning by hand.** Prefer adding the entry to `pinset.yml` and running
`content.yml`. A pin added by hand is not in the pinset, and
`scripts/content-pinset.sh` lists it under "cluster pins not in pinset.yml".

```bash
k3s kubectl -n content exec deploy/content -c cluster -- \
  ipfs-cluster-ctl --host /ip4/127.0.0.1/tcp/9094 pin add --name <domain> <cid>
k3s kubectl -n content exec deploy/content -c cluster -- \
  ipfs-cluster-ctl --host /ip4/127.0.0.1/tcp/9094 status        # per-peer state
```

- **Replication "everywhere" (`-1`/`-1`).** Every peer that is up pins every
  CID, and a peer that was down catches up from the shared pinset when it
  returns. A fixed 3/3 would refuse every new pin ("not enough peers to
  allocate CID") while any one box is restarting or down. Verified: with
  lith-1 scaled to 0, `pin add` succeeded on the other two, and lith-1 reported
  `PINNED` about a minute after it came back.
- **Trade-off: "pinned" means pinned on the peers that are up.** After an
  outage, check `status` for peers still `PIN_QUEUED`, `UNPINNED`,
  `PIN_ERROR` or `CLUSTER_ERROR`.
- **Size before pinning.** Every pin lands on every box. Nothing bounds the
  blockstore except what is pinned: `Datastore.StorageMax` (90 GB) is only the
  threshold for kubo's automatic GC, which is not enabled and never removes
  pinned blocks, and local-path does not enforce the 100 GiB claim. The
  playbook's size gate covers the pinset; for a pin added by hand, check the
  site's total size against free space on the smallest box's `/data` first.
  GC being off also means blocks fetched by a size check or a pin attempt that
  timed out stay in the repo.

**Cluster peers.**

- **Fixed identities.** Every peer lists all three cluster PeerIDs as CRDT
  trusted peers and dials the other two directly (`peer_addresses`).
- **Configured from the environment.** The image's `service.json` is created
  once; identity, secret, peers, replication factors and listen addresses are
  environment overrides applied on every start, so `k8s/content/deployment.yaml`
  is the source of truth. mDNS and relay hop are off.
- The private key and swarm secret are in the container's environment (the
  image reads them nowhere else). The same values are on the volume in
  `identity.json` and `service.json` (mode 0600, uid 10003), so this adds
  little exposure.

**kubo.**

- **Managed config, replaced on every start**, like the bootstrapper's:
  `roles/content/files/kubo-config.json` (committed, no secrets) plus the box's
  identity, bootstrap list and peering, delivered as the `kubo-config` Secret.
  The init container runs `ipfs init` on the first start and `ipfs repo migrate`
  plus `ipfs config replace` afterwards, then refuses to start unless the
  repo's PeerID is the expected one. New kubo defaults therefore cannot drift
  in across upgrades, and a change made through the RPC API is undone at the
  next restart. The role compares the running config with the managed one
  after every deploy (verified: a setting changed through the API fails the
  check, and a restart restores it).
- **Fixed identity and permanent peering** with the other two content kubos
  (TCP and QUIC on 4101). kubo keeps those connections up and exempt from
  trimming, so blocks one box has already fetched reach the others directly.
- Bitswap and the DHT **on** (`Routing.Type=auto`), unlike the bootstrapper.
  Connection manager 200/600.
- **Only root CIDs are announced** (`Provide.Strategy=roots`). A client that
  starts from a root (for example DNSLink to the site root, then path
  resolution) finds these nodes. A client asking the DHT for any other CID (a
  direct `ipfs://` link to a file or subdirectory) finds no provider unless it
  is already connected to one of them. The reason was contention with needle,
  which runs about 416 DHT lookups/sec on the same boxes. The two do not share a
  libp2p host or resource manager, only the host's CPU and sockets, and kubo
  0.43's sweeping provider batches reprovides by keyspace region, so the cost of
  `pinned` may be small. **Revisit once the site is pinned:** compare
  `ipfs provide stat` and kubo CPU under `pinned` and `roots`.
  **kubo 0.43 renamed `Reprovider.Strategy` to `Provide.Strategy`** and refuses
  to start while the old key is set; check it with `ipfs config Provide.Strategy`.
- **No Shipyard-operated services.** Autoconf is off: bootstraps from this
  project's `/dnsaddr/bootstrap.ipni.io` peers plus the pinned public list, no
  delegated routers, system DNS resolver. **AutoTLS is off**, so no
  `libp2p.direct` registration, certificate or `/tls/ws` address. Browsers
  reach IPFS through the bootstrappers' own WSS instead. Relay service off.
- **No HTTP gateway.** These nodes serve content over libp2p only. Which HTTP
  gateways put the site in front of browsers without an IPFS client, and who
  runs them after 2026-09-30, is not yet recorded (see Outstanding).

**Runtime.**

- One Deployment, `content`, with two containers (`kubo`, `cluster`) sharing
  the `content-repo` volume, mounted at `/repo` (`ipfs/`, `ipfs-cluster/`).
  Not at `/data`: both images declare `VOLUME /data/...`, and containerd mounts
  an anonymous volume on the OS disk over those paths unless a pod volume is
  mounted exactly there. `hostNetwork`, `Recreate`, uid/gid 10003 (distinct
  from needle's 10001 and the bootstrapper's 10002), read-only root
  filesystems.
- From the ~30% of each box not reserved for needle, shared with the
  bootstrapper: kubo requests 500m / 2 GiB (limit 4 CPU / 8 GiB), cluster
  250m / 512 MiB (limit 2 CPU / 4 GiB). **Initial guesses**, to tune once
  content is pinned.
- kubo startup and readiness run `ipfs diag healthy`; liveness is a TCP check
  on 5021 (an exec would count against the CPU limit). Cluster readiness runs
  `ipfs-cluster-ctl id`.
- **The APIs are unauthenticated on loopback, by decision.** Loopback is shared
  with the host and the other host-network pods, all of them this project's own
  workloads (needle, both Envoys and the bootstrapper, several internet-facing).
  A request from any of them to 9094 or 9095 changes the shared pinset, so
  **every box** would fetch, store and announce that content from this
  project's IPs. Changes to kubo's config through 5021 last only until the
  next restart. A compromised local process doing this is not considered a
  realistic threat, so plain `ipfs-cluster-ctl` works without credentials.

**Identities and adding a box.** `scripts/new-content-cluster-identity.sh
<box>` creates the box's cluster and kubo keys (`vault_content_cluster_privkey`,
`vault_content_kubo_privkey`), the shared swarm secret on first use
(`vault_content_cluster_secret`), and `host_vars/<box>/content.yml` with the
public PeerIDs derived from the vaulted keys. It never replaces a key, and
re-running it finishes an interrupted run. The role derives each PeerID from
its vaulted key before touching a box. **After adding a box, run
`content.yml` on all boxes:** the existing boxes' trusted peers, peer
addresses, kubo peering and 9096 firewall rules all name it.

**Verification** after every deploy: identities preflighted; the kubo RPC and
cluster REST APIs answer; the running kubo config equals the managed config;
the cluster peer runs its vaulted PeerID and sees the expected kubo; and, on a
full run, every cluster peer lists all three peers and every kubo is connected
to the other two content kubos. Then the pinset is loaded from one peer, and
on a full run every pin must reach PINNED on every peer (see "Pinset changes:
re-run the playbook").

### What it holds: the pinset

**IPFS Project websites only**, the ones the upstream collab cluster
(`collab.ipfscluster.io`, "IPFS Websites") carried: ipfs.tech and its docs,
blog, specs and web UI, the legacy `*.ipfs.io` sites and tools, and the
libp2p, IPLD and multiformats sites. The collab cluster's other pinsets
(Filecoin Params, Project Gutenberg, Wikipedia, Pacman.store, Ravencoin,
IPFS-search) are out of scope and must not be pinned here.

**`roles/content/vars/pinset.yml` is the source of truth.** `content.yml` reads
it on every run and pins whatever the cluster does not already hold. Each
entry has a `name` (the domain, also used as the pin's name), a `cid`, a
`description` and a `source`:

- `source: dnslink` (the default when absent): the CID is a dated snapshot of
  the site's DNSLink record. Every run re-resolves `_dnslink.<name>`. If it now
  points somewhere else, the new CID is pinned **as well** and the drift is
  reported; nothing is unpinned automatically. The sites are small, and losing
  a snapshot is worse than holding two. Drift pins carry the metadata
  `snapshot=dnslink-<date>`.
- `source: upstream-cluster`: recovered from the upstream cluster's pinset
  because the site no longer publishes DNSLink. It cannot be re-resolved; the
  CID is the only record of the site. If its content cannot be found on the
  network, the run **fails and names the domain**.
- Names under `recover_from_upstream` have no CID yet and are **pending**:
  skipped, named in every run's summary, not an error.
- `found_upstream_unclassified` has no entries left: the section was classified
  and removed on 2026-09-16 (see the comment block at the end of `pinset.yml`).
  The role still reads it, so re-adding the section reports those entries
  without pinning them, until someone moves them into `pinset`.
- `content_pin_exclude` (role defaults) names entries not to pin. It is empty:
  everything in `pinset.yml` is pinned, including `saftproject.com`, which the
  file itself suggests dropping as not an IPFS Project site — it is tens of MB
  and was in the upstream list, so it costs little to keep.

**Replication: every box holds every pin.** Pins are added from one peer only
(the first host of the run) and the cluster replicates its pinset to the
others, so the playbook never pins box by box. The cluster runs with
replication `-1`/`-1` (see "Pinning by hand" above), which with three peers
means three copies on three boxes; the pins do not override it with a fixed
3/3, which would refuse every new pin while any one box is down.

**Only roots are reprovided.** `Provide.Strategy` is `roots` (the kubo 0.43
name for `Reprovider.Strategy`): each pin's root CID is announced to the DHT,
not every block. needle runs about 416 DHT lookups/sec on the same boxes, and
reproviding every block of every site would compete with it. Clients reach a
site through its root (DNSLink, then path resolution) and fetch the rest over
Bitswap. See **kubo** above.

**Size gate.** Every pin lands on every box, so an entry larger than
`content_size_gate_gb` (default **5 GB**) is skipped and reported instead of
pinned. The size is first estimated from the root block alone (`ipfs files
stat`), so an oversized site is never downloaded just to be measured; smaller
entries are then measured exactly with `ipfs dag stat`, which fetches them.
**`dist.ipfs.tech` is gated**: it holds binary distributions, not a website,
and its root reported about **128 GB** on 2026-09-15, more than the 100 GiB
`content-repo` claim (and far more than the ~30 GB the upstream page listed
for all its sites). Pinning it is a deliberate decision: resize the claim,
then `-e '{"content_size_gate_allow": ["dist.ipfs.tech"]}'`.

**Timeouts.** A root is looked for for `content_root_timeout` (300 s) before
the entry counts as unretrievable; fetching a site and waiting for PINNED on
every peer each get `content_pin_timeout` (120 s). Several roots now have far
fewer providers than when they were published: the slowest site in the pinset
took about 8 minutes to fetch, while propagation to the other two peers took
under a minute.

An entry whose DAG cannot be fetched completely — one block with no reachable
provider is enough — is reported and **not** pinned, and costs a full
`content_pin_timeout` on **every** run, because a re-run is also how such an
entry eventually succeeds. The same cost falls on an entry that *is* pinned
but whose DNSLink has drifted to a root that cannot be fetched: every run
re-resolves it and tries. `cluster.ipfs.io` is in that state, so an hour-long
default would make every routine run take an hour. Raise it for the run
(`-e content_pin_timeout=3600`) when something large and slow is worth waiting
for. Blocks fetched before the timeout stay in the repo: nothing pins them,
and GC is off.

### Pinset changes: re-run the playbook

**`content.yml` is safe to re-run at any time, and re-running it is the
normal way to converge after `pinset.yml` changes**: when recovered entries
gain CIDs, when an entry is added, or when a site republishes. It only adds
pins the cluster does not hold, so a re-run with nothing new reports zero
changed tasks. It never unpins.

Every run ends with a summary: pins held and PINNED on every peer, what was
pinned on this run, DNSLink drift, gated entries, and everything not pinned,
by name. While any entry is pending, the last line names each one and says
what to do:

```
PINSET INCOMPLETE, 3 PENDING, NOT PINNED: docs.libp2p.io, ipld.io, dnslink.io -- re-run: ansible-playbook content.yml (once pinset.yml carries their CIDs)
```

Nobody is watching for that recovery to merge, so the playbook repeats this
on every run until nothing is pending. A run fails, after the summary, only if
an `upstream-cluster` entry cannot be retrieved, a `pin add` fails, or (on a
full run) a **pinset** entry is not PINNED on every peer within
`content_pin_timeout`.

**Pins added by hand are reported, not enforced.** The wait covers only the
CIDs `pinset.yml` asks for. A pin added with `ipfs-cluster-ctl pin add` is
counted and, if it is not PINNED everywhere, listed by name — but it cannot
hold up or fail a run, because the run did not ask for it and re-running
cannot converge it. That matters for content recovered by hand whose blocks
are not all fetchable: the cluster keeps retrying such a pin by itself
(`PIN_ERROR`, then a later attempt) without breaking every deploy. To have
`content.yml` keep a hand-added pin, add it to `pinset.yml`.

To see the state without reading YAML, `scripts/content-pinset.sh <box>` lists
pending entries first, then entries with a CID the cluster does not hold, then
the pinned entries with per-peer status and DNSLink drift, followed by the raw
`ipfs-cluster-ctl pin ls` and `status`.

### Content backup

Three boxes holding every pin is replication, not a backup: an unpin on any
box reaches all three, and losing the boxes or their provider loses the lot.
Some of it exists nowhere else: `dist.ipfs.tech` (the origin behind its
Worker), the `upstream-cluster` sites recovered from the retired collab
cluster, and users' pins through `pin.ipni.io`, which are not in `pinset.yml`.

So a CronJob, `content-backup` (`k8s/content-backup`, `roles/content/tasks/backup.yml`),
copies the pins to S3 every day at 03:17 UTC, from **one** box
(`content_backup_box`, chic-1: every box holds every pin, and it is closest
to the bucket in us-east-2):

- **One CAR per pinned root CID**, at `cars/<cid>.car`, exported with
  `ipfs dag export` from the content node's own kubo, offline (a pinned DAG
  is all local). A CID's content never changes, so a CAR already there is never
  uploaded again: a run with nothing new only lists the bucket, and a new
  `dist.ipfs.tech` release uploads its ~128 GB once. The first run uploads
  everything: about 131 GB (sing-1, 2026-12-14: 129 GB pinned, 128 GB of it
  `dist.ipfs.tech`; each CAR is complete, so the 2.2 GB the ipfs-blog
  snapshots share is uploaded more than once).
- **The pinset**, with names and metadata, at `pinsets/<date>.ndjson` (the
  cluster's `/allocations`), so the users' pins are recorded somewhere besides
  the cluster.
- **Nothing truncated reaches `cars/`.** Each CAR is streamed to `incoming/`
  and moved to `cars/` only when the export exited cleanly; the `ipfs` CLI
  fails on an error part way through the stream. A failed CID is named in the
  log and fails the Job; the next run tries it again.
- CARs are stored as Glacier Instant Retrieval (`content_backup_storage_class`):
  cheap to keep, readable in milliseconds when needed.

The bucket (`ipni-content-backup`, versioned) and its writer, the IAM user
`ipni-content-backup-writer`, are Terraform in ipni/terraform-deployments,
`aws/content-backup`, applied by hand. The writer can add and read but not
delete anything outside `incoming/`, so a compromised box cannot remove the
backup; an overwrite keeps the previous version for 90 days.

**Turning it on.** Apply `aws/content-backup`, create the writer's access key
(`aws iam create-access-key --user-name ipni-content-backup-writer`, see that
stack's README), and put it in `group_vars/ipfs_nodes/vault.yml` as
`vault_content_backup_aws_access_key_id` and
`vault_content_backup_aws_secret_access_key`. Then:

```bash
ansible-playbook content.yml -l chic-1 --check --diff   # the Secret and the CronJob, nothing else
ansible-playbook content.yml -l chic-1
k3s kubectl -n content create job --from=cronjob/content-backup content-backup-first   # don't wait for 03:17
k3s kubectl -n content logs -f job/content-backup-first
```

Until the key is in the vault, `content.yml` leaves the backup box as it is and
says so: vaults are per-operator copies, and an older copy must not remove a
working backup. Moving `content_backup_box` removes the CronJob and its Secret
from the old box on the next full run.

**Is it working?** `k3s kubectl -n content get cronjob,jobs` on the backup box:
the last Job succeeded, within the day. The log ends with
`pins: <n>, uploaded this run: <n>, failed: none`.

**Restoring.** From a machine with read access to the bucket:

```bash
aws s3 cp s3://ipni-content-backup/pinsets/<date>.ndjson .      # what was pinned, under which names
aws s3 cp s3://ipni-content-backup/cars/<cid>.car .
```

On a content box, stream it into kubo (no copy on disk) and pin it in the
cluster, which spreads it to the other boxes:

```bash
k3s kubectl -n content exec -i deploy/content -c kubo -- \
  ipfs --api=/ip4/127.0.0.1/tcp/5021 dag import --pin-roots=false < <cid>.car
k3s kubectl -n content exec deploy/content -c cluster -- \
  ipfs-cluster-ctl --host /ip4/127.0.0.1/tcp/9094 pin add --name <name> <cid>
```

For a whole lost cluster, rebuild the boxes, run `content.yml` (which re-pins
`pinset.yml` from the network where it can), then import whatever is still
missing from the CARs, `dist.ipfs.tech` and the users' pins first.

## Argo CD and monitoring

Monitoring (Prometheus, Loki, Alertmanager, Grafana, Alloy on every box) lives
in [ipni/infra](https://github.com/ipni/infra) and is deployed by Argo CD,
which runs on `argocd_hub` (lith-1). This repo does only what Argo CD cannot do
for itself:

* **First install of Argo CD**, with the same Helm chart and release name
  ipni/infra uses, plus the root Application that hands it over. After that
  Argo CD manages its own release from ipni/infra; `platform.yml` never touches
  it again, so upgrades and settings go there.
* **Registration**: on each other box, a `cluster-admin` service account for
  Argo CD, and 6443 opened to lith-1's address only (the one exception to the
  closed API server). lith-1 therefore holds an admin token for every box.
* **Secrets that cannot be in Git**: Argo CD's age key, which decrypts the
  SOPS-encrypted Secrets in ipni/infra (`vault_argocd_age_key`), the deploy key
  for ipni/infra while it is private (`vault_argocd_repo_ssh_key`, optional),
  and the Cloudflare DNS token for the monitoring certificate.
* **Firewall**: 8443 on lith-1 (Traefik for Grafana, Argo CD and metrics
  ingest) from Cloudflare's edge and the other boxes, and 8000 on sing-1
  (`healthchecks_host`, the hub's dead-man's switch) from lith-1.

**It runs from CI** (see "Running playbooks from CI"). "Touching it" means
`platform.yml`, its roles (`argocd`, `monitoring`, `ufw_allowlist`),
`group_vars/`, `inventory/`, `ansible.cfg`, `scripts/ci-playbook.sh` or the
workflow itself. A `group_vars` change for another service therefore also
offers an apply; with nothing of its own changed, it changes nothing.

It restarts nothing that serves traffic, so it runs every box in one batch: the
hub registers the others using what they produced earlier in the same run.

CI has no vault files, so `platform.yml`'s vault variables come from
repository secrets (`scripts/ci-playbook.sh` maps them):

| Secret | Becomes |
|---|---|
| `ARGOCD_AGE_KEY` | `vault_argocd_age_key`: Argo CD's age key (public half in ipni/infra's `.sops.yaml`) |
| `CLOUDFLARE_DNS_TOKEN` | `vault_cloudflare_dns_token`: the same token cert-manager uses for WSS |
| `ARGOCD_REPO_SSH_KEY` | `vault_argocd_repo_ssh_key`: optional, only while ipni/infra is private |

From an operator's machine it still works as usual, with the same variables
in the vault: `ansible-playbook platform.yml --check --diff`.

## Running playbooks from CI

`site.yml`, `platform.yml` and `cve.yml` run from CI. The others (`routing.yml`,
`bootstrap.yml`, `content.yml`, `k3s-upgrade.yml`) deliberately stay on an
operator's machine for now: they need the vault (for `bootstrap.yml` and
`content.yml` that includes permanent identity keys), and a `routing.yml` run
takes about an hour per box. `routing.yml`, `content.yml` and `bootstrap.yml`
are meant to move to Helm charts later, deployed by Argo CD like the monitoring
stack, so CI is not given their secrets in the meantime. The CI playbooks are
all part of the repo's one workflow
(`.github/workflows/ci.yml`), so a merge starts a single run:

| When | What |
|---|---|
| Pull request touching a playbook | the checks, then `--check --diff` of it against the boxes (forks get no secrets and are skipped) |
| Merge to `main` touching a playbook | the checks, then a dry run of the merged commit, then the real run, once a required reviewer has read the dry run and approved it in the `production` environment |
| Actions → ci → Run workflow | the checks, plus for the chosen `playbook`: `check` (dry run) or `apply` (dry run, then the approved run), optionally `--limit`ed |

Each dry run writes what it would change, per box and task, on the run's
summary page; approve only if that is what you expect. Each playbook needs its
own approval. When a merge touches both, `site.yml` goes first, and
`platform.yml`'s dry run starts only once `site.yml` is applied (and not at
all if it failed or was rejected).

On `main`, each playbook queues in its own concurrency group (`site-main`,
`platform-main`): never two runs of one playbook at once, and a newer merge
replaces an older one still waiting for approval, so the latest `main` is what
gets applied. The two groups are separate, so a `site.yml` and a
`platform.yml` apply from *different* merges can overlap; approve one at a
time if that matters.

CI signs in with its own SSH key, `keys/github-actions.pub` in
`admin_pubkey_file` (secret `ANSIBLE_SSH_PRIVATE_KEY`), and only connects to
the host keys pinned in `inventory/known_hosts`. Copies of every CI secret are
in 1Password (IPFS account, Compass vault): GitHub cannot show them again. To
revoke CI's access to the boxes, remove its line from `admin_pubkey_file` and
re-run the hardening role.

**site.yml.** "Touching it" means `site.yml`, its roles (`common`,
`hardening`, `k3s`, `storage`), `group_vars/`, `host_vars/`, `keys/`,
`inventory/`, `ansible.cfg`, `scripts/ci-playbook.sh` or the workflow. It needs
no secrets beyond CI's SSH key. It can lock everyone out (sshd, ufw, the admin
keys) or restart k3s, so:

* CI only maintains boxes that are already hardened: it sets
  `site_require_hardened`, and a box that does not accept the admin key fails
  the run instead of falling back to root. Building a new box (bootstrap mode,
  `vault_root_password`) stays an operator's job.
* With `production_rollout` it goes one box at a time. After each box it
  proves a fresh SSH login as the admin user with `sudo` still works, that
  every key in `admin_pubkey_file` is still in `authorized_keys`, and that
  `sshd -t` accepts the configuration sshd would load on its next start. The
  first box that fails anything ends the run, leaving the others untouched.
  These checks run with any `--tags`, and in dry runs too.
* It does not run `apt upgrade` on a hardened box (`common_apt_upgrade`), so a
  merge never pulls in a whole-system upgrade.

If CI does lock itself out, an operator's key or the break-glass key (AGENTS.md)
still gets in, unless the change removed those too, which the key check above
stops after the first box.

**cve.yml.** The CVE-2026-98432 filter on sf and sf2 (`infra_boxes`),
ipni/infra's indexers. "Touching it" means `cve.yml`, the hardening role's
CVE tasks, templates and defaults, `host_vars/sf*/`, CI's public key, and the
shared paths above. It runs on its own, in `cve-main`: it needs nothing from
`site.yml` or `platform.yml`, and they never touch these boxes.

CI signs in there with the same key, but not as `ipni`, which these boxes do
not have, nor as the operators' `user`, whose sudo wants a password. It uses
an account of its own, `ipni-ci` (`infra_ci_user` in
`group_vars/infra_boxes/main.yml`, read by `scripts/ci-playbook.sh`): key
only, password locked, passwordless sudo, so it is root on those boxes.
`cve.yml` creates and keeps it, with only CI's key installed. CI cannot
create it itself, so the **first run on each box is an operator's**, from the
branch that adds it: `ansible-playbook cve.yml -K -l sf`, then `-l sf2`. Until
then CI's dry runs fail to connect. To revoke CI's access there, remove the
account's tasks from `cve.yml`, then on each box `sudo userdel -r ipni-ci` and
`sudo rm /etc/sudoers.d/90-ipni-ci`.

## Secrets

**This repository is public, so no credentials are committed, not even
encrypted.** They live in `ansible-vault` files that sit where Ansible expects
them but are gitignored (`vault.yml`), encrypted with `.vault_pass` (also
gitignored). Get both from the operators' secret store before running any
playbook, and put updated copies back after every change. **Neither can be
recreated:** the bootstrap private keys are the permanent PeerIDs published in
DNS.

| File | Variables |
|------|-----------|
| `host_vars/<box>/vault.yml` | `vault_root_password`, `vault_console_password` (provider console), `vault_bootstrap_privkey`, `vault_bootstrap_api_token`, `vault_content_cluster_privkey`, `vault_content_kubo_privkey`; on chic-1 also `vault_bootstrap_b_privkey`, `vault_bootstrap_b_api_token` |
| `group_vars/ipfs_nodes/vault.yml` | `vault_route_origin_tls_key`, `vault_origin_pull_ca_key`, `vault_origin_pull_client_key`, `vault_cloudflare_dns_token`, `vault_content_cluster_secret`, `vault_content_pin_users` (remote pinning users, see "Remote pinning"), `vault_content_backup_aws_access_key_id` and `vault_content_backup_aws_secret_access_key` (optional, see "Content backup"), `vault_argocd_age_key` and optionally `vault_argocd_repo_ssh_key` (see "Argo CD and monitoring") |

The per-box files were generated from a plaintext `servers.txt` by
`scripts/bootstrap-vault.sh`; that file was never committed and has since been
deleted. Bootstrap identities come from `scripts/new-bootstrap-identity.sh`,
or for the legacy `bootstrap.libp2p.io` ones from
`scripts/import-bootstrap-identities.py` (see "Changing an identity"), whose
backups of the previous vaults belong in the secret store too.
Edit in place with `ansible-vault edit <file>`. The playbooks fail early with
the variable's name when one is missing.

### Rotating the Cloudflare DNS token

`vault_cloudflare_dns_token` is the token cert-manager uses for its DNS-01
challenges: the bootstrappers' WSS certificates, `pin.ipni.io`, and the
monitoring hub's certificate on lith-1. It needs **Zone:Zone:Read and
Zone:DNS:Edit on `ipni.io`**, in the Cloudflare account that holds the zone.
Without Zone:Read, `tokens/verify` still says `active` but cert-manager finds
no zone ("Found no Zones for domain _acme-challenge..."). A token does not
follow a zone to another account.

To roll it, put the new value in `group_vars/ipfs_nodes/vault.yml` and in the
`CLOUDFLARE_DNS_TOKEN` repository secret (or CI puts the old one back), then
write only the `cloudflare-api-token` Secrets:

```bash
ansible-playbook bootstrap.yml --tags cloudflare-token --check --diff
ansible-playbook bootstrap.yml --tags cloudflare-token   # every bootstrap instance's namespace
ansible-playbook content.yml   --tags cloudflare-token   # content (pin.ipni.io)
ansible-playbook platform.yml  --tags cloudflare-token   # monitoring, lith-1 only
```

The tag selects the Secret task, the read-only checks its conditions use and
the includes that lead to them, nothing else: no rollout, restart, pinning or
peering check. `no_log` hides the value; a changed Secret shows as `changed`.
cert-manager reads the Secret on its next retry (up to 30 minutes) and Envoy
picks up a renewed certificate without a restart.

A challenge that was being cleaned up while the old token was in place stays
stuck on its finalizer (`Error cleaning up challenge: Found no Zones...`) and
blocks a new Order with the same name. Delete its CertificateRequest
(`k3s kubectl delete certificaterequest -n <ns> <name> --wait=false`):
cert-manager issues the next one under a new name, and the current
certificate keeps being served until it is replaced.

The password fact is set with `no_log: true`, so the root password does not
appear in output even at `-vvv`.


Recovery is via the **provider KVM/web console** using the console password in
the vault. SSH has no password fallback by design.

On Cherry Servers (the indexers) the console is the server's Supermicro BMC:
the portal's Console → Connect, then the BMC login, then Remote Control →
iKVM/HTML5, and `root` at the Debian prompt. The BMC login and the root
password are in 1Password. Type the password with the iKVM's on-screen
keyboard: the iKVM sends a US layout, so typing on any other layout sends
different characters and the login fails.

## CI

Nothing in CI talks to a box; there is no environment to test against. What it
checks is **drift** — the failure mode this repo has actually had, where a
generated file, a checksum or a section list quietly stops matching the thing
it describes. Manifests are rendered first (`scripts/render-manifests.yml`, the
same path a deploy takes), so what is checked is what would be applied:

| Check | Catches |
| --- | --- |
| `ansible-playbook --syntax-check` on all six playbooks | a role edit that breaks a playbook nobody ran |
| `ansible-lint`, `yamllint` | the rest, minus the style rules in `.ansible-lint` |
| `kubectl kustomize` on every rendered `k8s/*/` | a patch or digest pin that no longer applies |
| rendering at `needle_instances` 1, 2 and 4 | the Deployments and Envoy's endpoint list falling out of step |
| `sha256sum -c` on `cert-manager.yaml` | the vendored release manifest changing under its pin |
| `bootstrap-dns.py \| diff - dns.txt`, and `--libp2p` against `dns-libp2p.txt` | the DNS files drifting from their generator |
| `python3 -m unittest scripts/test_libp2p_identity.py` | a change to how PeerIDs are derived (Ed25519 and RSA) |
| every `pinset.yml` section is in the role's `known_sections` | a section the content role silently ignores |
| `shellcheck scripts/*.sh` | the usual shell traps |

The same workflow also runs `platform.yml`, the one part that does talk to
the boxes, and only after every check above has passed (see "Argo CD and
monitoring").

The Cloudflare range check is a separate weekly workflow rather than part of
this one, because it reaches `api.cloudflare.com`: an outage there should not
turn an unrelated pull request red.

## Outstanding manual steps

- [x] ~~Cutover from `someguy` to `needle`~~ — done 2026-09-18. Deployed
      `ghcr.io/ipni/needle:v1.0.0` (index digest
      `sha256:65cfdabeb5eb1a616960ac9aab1e2c4663802c8fabb3ae84fb87151006b6ada6`,
      amd64 manifest `sha256:f31bd19df98216b6418cb6c007fe5ce2559c7ed430d60bf18c0929e74d5671f3`)
      to all three boxes via `routing.yml -e production_rollout=true`. The old
      `someguy` namespace and its four PVCs (`someguy-data`, `someguy-b-data`,
      `someguy-c-data`, `someguy-d-data`) were deleted on each box; the
      corresponding `local-path` PVs were released with them. All four needle
      pods run per box, Envoy proxies to 127.0.0.1:8190-8193, and public
      lookups return provider records on every site. The warm gate was skipped
      for lith-1 and chic-1 (`-e needle_rollout_wait_warm=false`): all boxes
      started cold with no address-book snapshot to restore, and
      `needle_cached_addr_book_peer_state_size` plateaued at ~4000 (gate wants
      15000) while `needle_dht_accelerated_ready` was already 1. The gate
      measures the cached address book, not the DHT routing table; re-verify
      the three gauges on each box before treating the fleet as fully warm.
- [ ] **Store the vault files and `.vault_pass` in the operators' secret
      store.** They are no longer in git; until then this machine holds the
      only copy.
- [ ] **Rotate the root passwords.** They sat in plaintext in `servers.txt`.
      Root SSH login is now disabled, so they only matter for console access,
      but rotating is good hygiene. Then record the new values with
      `ansible-vault edit` (`bootstrap-vault.sh` needs `servers.txt`, which is gone).
- [x] ~~Delete the plaintext file~~ — `servers.txt` has been deleted
- [x] ~~Cloudflare DNS records, Full (strict) configuration rule, origin
      certificate~~ — done. Verified end to end through Cloudflare on all three
      boxes: `/version` 200, streaming provider lookups, `/debug/` 404, and each
      request's `cf-ray` appears in the correct box's Envoy access log.
- [x] ~~Run `scripts/check-cloudflare-ranges.sh` periodically (cron or CI)~~ —
      `.github/workflows/cloudflare-ranges.yml` runs it weekly and on demand.
      Real drift fails the run; Cloudflare being unreachable only warns.
- [x] ~~Create the `bootstrap.ipni.io` DNS records~~ — live and verified; `dns.txt` is the source.
- [x] ~~Upgrade k3s off v1.31 and enable Secret encryption~~. All boxes are on
      v1.36.4+k3s1 via `k3s-upgrade.yml`, with encryption verified in the datastore.
- [ ] Delete the pre-encryption backups in `/var/lib/rancher/k3s-backups` once
      the upgrade no longer needs a rollback path; they contain plaintext Secrets.
- [ ] Watch kubo / go-libp2p / ipfs-cluster releases and security advisories; kubo is unmaintained after
      2026-09-30. Review `bootstrap_public_peers` once the official nodes' future is known.
- [ ] **WSS for the bootstrappers:** add `vault_cloudflare_dns_token` to
      `group_vars/ipfs_nodes/vault.yml`, run `bootstrap.yml`, then import the
      `tcp/4443/wss` records from `dns.txt`.
- [x] ~~Before putting these boxes behind the live Cloudflare router~~ — the
      router is the `delegated-ipfs.dev` load balancer in the "IPFS Public
      Utilities" Cloudflare account (Enterprise). It sends the
      `route-<box>-origin.ipni.io` names as its per-origin Host override; they
      are in `domains` in `k8s/route-origin/envoy.yaml.j2`. Its health checks
      use `/version`, expecting `Client: needle`.
- [ ] **Enable Authenticated Origin Pulls** once the zones are known (see
      "Deferred: Authenticated Origin Pulls"). The `delegated-ipfs.dev` zone
      must also get the client certificate.
- [ ] Add the Cloudflare rate limiting rule (see Cloudflare configuration).
- [ ] Tune needle resources and Envoy's rate limits against real traffic metrics.
- [ ] **Three sites have no CID anywhere:** `docs.libp2p.io`, `ipld.io` and
      `dnslink.io` are under `recover_from_upstream`, and the 2026-09-16 search
      found them nowhere in the upstream pinset listings committed beside
      `pinset.yml`. Every run names them until they are resolved. All three are still live over HTTPS, so the remaining routes
      are asking their maintainers to republish DNSLink, or mirroring the live
      site under a new CID — a new copy, not the original, needing its own
      `source`. (`js.ipfs.io` was in this list and is now pinned, from a copy
      found outside the upstream listing.)
- [x] ~~Classify the upstream leftovers~~ — the 724 entries recovered from the
      upstream cluster were triaged on 2026-09-16 and the
      `found_upstream_unclassified` section was removed. They are CI build
      history (badbits, ipfs-specs, ipfs-docs, ipfs-website builds) and
      out-of-scope sites, not sites this cluster is missing; the reasoning and
      the group counts are in the comment block at the end of `pinset.yml`.
      Every CID remains in the raw listings committed beside it, so any one of
      them can still be adopted before the upstream cluster shuts down on
      2026-09-30.
- [x] ~~Two hand-added pins are not in the pinset~~ — `ipfs.io-legacy` and
      `ipfs.io-legacy-2` were unpinned on 2026-09-16. Both had been retrying
      for 60+ attempts per peer and sat in `PIN_ERROR` on all three; the
      cluster now holds 23 pins with no `PIN_ERROR` anywhere. Their CIDs are
      recorded in `pinset.yml` under `unpinned` should either be wanted back.
- [ ] **`cluster.ipfs.io` is pinned, but not at its live DNSLink root.** The
      site is PINNED 3/3 from an upstream snapshot. Its live DNSLink root is a
      different, older CID whose DAG cannot be completed: 36 of its 46 links
      are unretrievable. That is upstream garbage collection — the blocks are
      gone, not merely hard to reach — so no amount of retrying or better
      connectivity recovers it. Every run still re-resolves DNSLink, reports
      the difference and pays one `content_pin_timeout` trying. Either accept
      the snapshot as the record of the site, or have it republished so
      DNSLink points at something fetchable.
- [ ] Decide whether `dist.ipfs.tech` (~128 GB, binary distributions) belongs
      here; if so, resize `content-repo` first (see "Size gate").
- [ ] Tune the content node's resources from observed use now that the sites
      are pinned, and compare `Provide.Strategy` `roots` against `pinned`.
- [ ] Record which HTTP gateways serve the website to browsers without an IPFS
      client, who operates them, and whether they continue after 2026-09-30.
- [ ] Set up monitoring/alerting (in progress: `platform.yml` here, the stack in
      ipni/infra), and scrape `/debug/metrics/prometheus`. Include
      `/data` usage: the bootstrappers' DHT record store grows with traffic, the
      content repos grow with every pin on every box, and local-path enforces
      neither the 20 GiB nor the 100 GiB claim.
- [ ] Optional: every box's host `resolv.conf` lists its two provider
      nameservers twice, so kubelet warns and keeps only three entries. DNS
      works; de-duplicating would silence the warning. Not on indexers-amst1,
      whose provider resolvers stopped answering (2026-12-21): it uses public
      ones instead (`common_dns_servers` in its host_vars).

## Layout

```
ansible.cfg               inventory, vault and SSH defaults
inventory/hosts.yml       the boxes and their groups
group_vars/managed_boxes/ what every built box shares (admin user, firewall, k3s, sysctl, Argo CD)
group_vars/ipfs_nodes/    the IPFS boxes' own settings (rollout, bootstrappers)
group_vars/indexers/      the indexers' own settings
host_vars/<box>/main.yml  an indexer's site and storage
host_vars/<box>/vault.yml   encrypted per-box credentials (gitignored, see Secrets)
roles/{common,storage,hardening,k3s}/   base preparation
roles/needle/            needle firewall + deploy
roles/route_origin/       Envoy origin: cert preflight, Cloudflare allowlist, TLS secret
  tasks/verify.yml        post-deploy request checks (paths, Host, traversal; AOP when enforced)
roles/kustomize_apply/    shared: ship, dry-run/apply, wait, prune stale ConfigMaps
roles/ufw_allowlist/      shared: open a port to an exact source list, removing rules for dropped sources
roles/argocd/             Argo CD's first install on argocd_hub, cluster registration, age key, 6443 to the hub
roles/monitoring/         firewall and Cloudflare token for the monitoring stack in ipni/infra
k8s/needle/              needle kustomize manifests; the Deployments are .j2, rendered from needle_all_instances
k8s/route-origin/         Envoy kustomize manifests and envoy.yaml.j2 (needle endpoints rendered)
k8s/bootstrap/            kubo bootstrapper manifests (deployment, repo PVC)
k8s/bootstrap-wss/        Envoy TLS proxy for the bootstrappers' WSS listener
k8s/content/              content cluster node manifests (kubo + ipfs-cluster, repo PVC)
k8s/content-pin/          Envoy TLS proxy for the content cluster's remote pinning API (pin.ipni.io)
k8s/content-backup/       CronJob that copies the content cluster's pins to S3 as CAR files (one box)
roles/content/            content firewall, identity preflight, kubo config + cluster Secrets, deploy, checks, pinset loading
  files/kubo-config.json  base content kubo config (no identity)
  vars/pinset.yml         the content cluster's pinset (IPFS Project websites), source of truth
host_vars/<box>/content.yml    the box's ipfs-cluster and content kubo PeerIDs
k8s/cert-manager/         pinned cert-manager release manifest (WSS and pinning certificates)
roles/cert_manager/       cert-manager deploy and webhook readiness
roles/bootstrap/          kubo config from base + vaulted identity, Secret, deploy, checks
  files/kubo-config.json  base kubo config (no identity)
host_vars/<box>/bootstrap.yml  the box's permanent bootstrapper PeerID
certs/                    origin CSR + certificate, origin-pull CA + client certificate (public)
group_vars/ipfs_nodes/vault.yml  encrypted origin TLS key, origin-pull CA and client keys (AOP, deferred),
                          Cloudflare DNS token (WSS certificates) (gitignored, see Secrets)
scripts/bootstrap-vault.sh  servers.txt -> encrypted vaults (one-time; source now deleted)
scripts/kubectl-tunnel.sh   SSH tunnel to a box's API server
scripts/check-cloudflare-ranges.sh  pinned Cloudflare ranges vs Cloudflare's API
scripts/routing-load.sh     closed-loop load test, run from anywhere
scripts/routing-rate-test.sh  open-loop load test with box-side metrics, run ON the box
scripts/routing-compare.sh          our route-<box>.ipni.io vs delegated-ipfs.dev (results, latency, errors)
scripts/routing-compare-cids.txt    fixtures for routing-compare.sh
scripts/new-bootstrap-identity.sh   create a box's permanent bootstrapper identity
scripts/import-bootstrap-identities.py  import the legacy bootstrap.libp2p.io keys into the vaults
scripts/libp2p_identity.py          derive/verify PeerIDs from kubo keys, Ed25519 and RSA (used by the preflight)
scripts/test_libp2p_identity.py     its unit tests
scripts/bootstrap-dns.py            generate dns.txt and dns-libp2p.txt from inventory + PeerIDs
scripts/render-manifests.yml        render k8s/*/*.j2 the way a deploy does, to read or kustomize build
scripts/wss-check/                  dial the bootstrappers over WSS from Node or headless Chrome
scripts/new-content-cluster-identity.sh  create a box's content cluster and kubo identities (and the cluster secret)
scripts/content-pin-user.py         add, remove and issue tokens for remote pinning users
scripts/content-pinset.sh           a box's cluster pins and per-peer status beside pinset.yml (pending first)
scripts/fetch-upstream-entry.sh     fetch one upstream-recovered CID straight from the upstream peers and pin it
scripts/recover-upstream-pinset.sh  capture the upstream collab cluster's pinset as a follower (fetches no content)
dns.txt                   Cloudflare-importable bootstrap DNS records (generated)
dns-libp2p.txt            bootstrap.libp2p.io records for the legacy identities (generated)
site.yml                  base preparation playbook, run from CI
k3s-upgrade.yml           k3s upgrade, one minor version at a time, backup per step
cve.yml                   the CVE-2026-98432 filter alone, on sf and sf2 (infra_boxes), run from CI
platform.yml              Argo CD (first install) and the monitoring stack's prerequisites, run from CI
scripts/ci-playbook.sh    CI's wrapper for site.yml and platform.yml: secrets to variables, SSH key, pinned host keys
inventory/known_hosts     the boxes' SSH host keys, pinned for CI
keys/*.pub                the SSH keys allowed in as the admin user: takgn, nymd, byo, break-glass, CI (admin_pubkey_file)
routing.yml               routing service playbook (needle + origin)
bootstrap.yml             bootstrap node playbook (with cert-manager)
content.yml               content cluster node playbook (deploy, load the pinset, wait for PINNED, summary)
.github/workflows/ci.yml  drift checks (playbook syntax, lint, kustomize build, generated files, shellcheck), then site.yml and platform.yml: dry run on PRs, approved run on merge
.github/workflows/cloudflare-ranges.yml  weekly pinned-vs-published Cloudflare range check
```
