# Using the playbook

The playbook deploys a Janitor instance onto one Debian 13 host. Every
service runs as a rootless podman container under systemd, next to
PostgreSQL and Redis. Caddy serves them on the host's public addresses.

## Before you start

- A Debian 13 host with an `ansible_user` that can use sudo without a
  password (or add `--ask-become-pass`), reachable over SSH with its
  host key in your `known_hosts`.
- A DNS name for it (`janitor_domain`), with ports 80 and 443 open so
  Caddy can get a certificate. For a test host without one, set
  `caddy_self_signed: true`.
- On the machine you run the playbook from: `ansible-core` and the
  collections in `ansible/requirements.yml`.
- The first run builds every image from the checkout.
  `use_prebuilt_images: true` pulls the published images instead.

## Deploying

In `ansible/`:

1. Install the collections:

   ```
   ansible-galaxy collection install -r requirements.yml
   ```

2. Put your host into `inventory.ini`.

3. Write a vars file with at least `janitor_domain` and
   `janitor_github_org`. The defaults and their comments are in
   `group_vars/all.yml`.

4. Write a secrets file outside the repository, encrypted with
   ansible-vault if you like:

   ```
   janitor_db_password: "..."
   worker_password: "..."
   breezy_whoami: "Janitor Bot <bot@example.com>"
   ```

   The optional secrets (a GitHub token, the site login) are listed at
   the top of `group_vars/all.yml`.

5. Run the playbook (add `--ask-vault-pass` for an encrypted file):

   ```
   ansible-playbook site.yml -e @my-instance.yml -e @~/janitor-secrets.yml
   ```

With `breezy_github_token` set, each run prints the bot's SSH public key.
Add it to the bot's GitHub account before the first pull request is
opened.

The packages your campaigns need on the worker go in
`janitor_worker_extra_packages`, for example `[lintian-brush]` for the
lintian-fixes campaign, and your merge proposal templates in
`janitor_proposal_templates`.

The worker image installs those packages from Debian testing. The ones
also in `janitor_worker_unstable_packages` (by default lintian-brush and
debian-codemods, often missing from testing) come from unstable.

To resume a run, the runner hands the worker the URL it found the
codebase's earlier result branch at. It looks in its own janitor.conf,
whose `git_location` and `bzr_location` point at the stores through
Caddy (`janitor_runner_vcs_location`, by default `janitor_external_url`),
so a worker on another host can open it. The other services use the
stores' loopback ports.

## Several hosts

Put the control host into `[control]` and each worker host into
`[worker]` in `inventory.ini`, each worker with its own `worker_name`
and its own password in `janitor_workers` (the control host registers
every worker, and each worker host gets only its own entry). A worker
host runs only janitor-worker, and needs no PostgreSQL or Redis.

What a worker host has to reach, and under which name:

| From | To | Port | For |
| --- | --- | --- | --- |
| each worker host | control host, `janitor_domain` | 443 | the runner (`/runner/`), and the git and bzr stores (`/git/`, `/bzr/`) to fetch and push the result branches |
| each worker host | control host, `janitor_domain` | 80 | the apt repository, which the sbuild chroot reads without TLS |
| each worker host | control host, `janitor_domain` | 443 | the dependency server (`/ognibuild-dep/`, from `ognibuild_dep_clients` only), with `enable_ognibuild_dep` |
| each worker host | control host | 3142 | the apt cache, with `enable_apt_cacher_ng` |
| control host | each worker host, `janitor_worker_address` | 9821 | the runner's checks of the worker; no login, so let only the control host reach it |

The worker sends its login only to the host of its `--base-url`
(`janitor_external_url`), so the runner hands it the stores under the
same name (`janitor_runner_vcs_location`): every URL a worker gets has
`janitor_domain` as its host. With `caddy_self_signed`, each worker host
trusts the control host's certificate, which the playbook fetches when
it runs.

## Optional parts

Each is off by default; the variables and their defaults are in
`group_vars/all.yml`.

- `enable_auto_upload`: janitor-auto-upload signs every successful
  Debian build with `auto_upload_debsign_keyid` and dputs it to
  `auto_upload_dput_host`. `enable_auto_upload_target` adds a local
  test target: a test-only key and an incoming directory on the control
  host.
- `enable_ognibuild_dep`: ognibuild's dependency server, for generic
  builds. `enable_generic_campaign`: a "generic" campaign, which builds
  a codebase with ognibuild, without a Debian package.
- `janitor_sbuild_extra_sources`: more apt sources in the sbuild chroot,
  each with its own key. `janitor_sbuild_chroot_extra_packages`: more
  packages in it. `janitor_sbuild_build_environment`: environment for
  every build, such as `DEB_BUILD_OPTIONS: parallel=4`. A change of the
  chroot's settings remakes it at the next run.
- `janitor_worker_memory_max`: MemoryMax= of the worker's unit.
  `janitor_worker_extra_ca_certificates`: CA certificates the worker
  image trusts. `janitor_worker_environment`: environment of the worker
  container, which its builds outside sbuild inherit.
- `janitor_differ_task_memory_limit`, `janitor_differ_task_timeout`,
  `janitor_differ_precache_concurrency` and
  `janitor_differ_diffoscope_command`: the differ's limits for each
  debdiff and diffoscope, empty for the differ's own defaults.
- `enable_forge_cache`: a caching proxy between each worker host's
  worker and GitHub (and gitlab.com), see below.
- `enable_dns_guard`: a resolver on every host that answers the domains
  of a blocklist as not existing, see below.
- `enable_gitea`: Gitea on the control host at `https://<gitea_domain>/`,
  with test users and repositories, to try publishing against, and with
  `gitea_site_login` the site's login. Janitor's published images have
  Breezy 3.3, which has no Gitea forge: publish can push to Gitea (a
  publish policy with mode `push`), but not open pull requests there.
- `enable_garage` with `janitor_logs_location: s3://BUCKET`: the build
  logs in a local S3 server. A real S3 bucket needs only
  `janitor_logs_location`, `janitor_s3_endpoint_url` and the key.
- `enable_tracing`: Jaeger, which every service sends its spans to.
- `enable_apt_cacher_ng`: an apt cache for the sbuild chroot and the
  builds in it.
- `enable_mail_filter` and `enable_mta`: janitor-mail-filter, and a
  Postfix that delivers only locally and pipes the bot's mail into it.
- `enable_monitoring`: see below, with `enable_alertmanager`.

`janitor_derived_images` derives a service's image with packages from
Debian unstable (by default publish with python3-breezy, whose testing
version fails every forge lookup), as the worker's own derived image
does.

## The forge cache

GitHub answers 60 API requests an hour per address without a token,
and every worker behind one address shares them; many clones at once
also meet its limits. With `enable_forge_cache: true`, each worker host
runs nginx between its worker container and GitHub (and gitlab.com with
`forge_cache_forges: [github, gitlab]`). The worker container resolves
the forges' names to `forge_cache_address`, a loopback address whose
ports 443 and 80 an nftables table leads to nginx and whose other ports
it refuses at once (so git over SSH to a forge fails fast). The proxy's
TLS certificate comes from a CA the host makes, which may sign only for
the forges' domains, and which the worker image trusts.

The proxy keeps answers for `forge_cache_valid` (git refs are always
fetched again) and keeps the requests it sends each forge under the
rates in `forge_cache_lanes`: the API, the API with a token, git over
HTTP, downloads (release tarballs, tag and release pages) and the rest.
Above a lane's rate it serves a stale copy if it has one, or answers
429. It answers signature probes next to GitHub's tarballs (which
GitHub always answers 404) and plain HTTP (a 301 to HTTPS) itself.

A token raises GitHub's API limit to 5,000 requests an hour. Keep it in
a file outside the repository and name the file in
`forge_cache_token_files`, for example
`{github: /home/you/secrets/github-forge-cache.token}`, then run the
playbook again. `group_vars/all.yml` says which token to make. The
proxy sends it only on the API lane.

The cache logs a line per request. To count those it sent upstream, by
lane and status, as `ansible_user` on a worker host:

```
podman logs --since 1h janitor-forge-cache 2>&1 | awk '$1 == "limiter" { print $2, $3 }' | sort | uniq -c
```

The `rl=` field is the forge's API quota left.

## The DNS guard

With `enable_dns_guard: true`, every host gets dnsmasq on
`dns_guard_address` as its only resolver in `/etc/resolv.conf`, which
the host's own processes and its containers use. It answers every name
under `dns_guard_blocked_domains` as not existing, so that no build,
worker or service reaches those hosts by name, except the names under
`dns_guard_allowed_domains`, and asks the upstream servers for the rest:
`dns_guard_upstream_servers`, or the host's resolvers from before the
guard, which the first run saves in `/etc/janitor-dns-guard/`. For
example, to keep a test instance away from a domain but one of its
hosts:

```
enable_dns_guard: true
dns_guard_blocked_domains: [example.net]
dns_guard_allowed_domains: [mirror.example.net]
```

The playbook keeps dhclient, dhcpcd and NetworkManager from rewriting
`/etc/resolv.conf`. On a host where systemd-resolved answers lookups, as
on Debian's cloud images, glibc asks it before `/etc/resolv.conf`, so the
playbook stops and masks it, and the guard asks the servers it asked.
With `enable_dns_guard: false` the playbook puts the old
`/etc/resolv.conf` back, and starts systemd-resolved again if it stopped
it. `dns_guard_check_name` is a name only the guard answers, to check
that a host or container asks it (`getent hosts janitor-dns-guard.invalid`),
and `dns_guard_log_queries: true` logs every query into the journal of
`janitor-dns-guard.service`. Programs with their own resolver, or that
connect to an address instead of a name, are not covered.

## Checking it

As `ansible_user` on the host:

```
systemctl --user list-units 'janitor-*'
curl -s http://127.0.0.1:9911/health
```

The site is at `https://<janitor_domain>/`. To build a codebase, add it
and a candidate to the runner and schedule a run (lintian-fixes needs
`lintian-brush`, see above). The candidate's
`publish-policy` names one of `janitor_publish_policies`: `build-only`
only builds, and `propose` opens a pull request once the run is
approved (see [Review and publishing](https://github.com/janitor-team/janitor/blob/main/docs/runs.md#review-and-publishing)
in the Janitor documentation).

```
curl -s -X POST -H 'Content-Type: application/json' http://127.0.0.1:9911/codebases \
  -d '[{"name": "sysvbanner", "vcs_type": "git", "branch": "master",
        "url": "https://salsa.debian.org/debian/sysvbanner.git",
        "branch_url": "https://salsa.debian.org/debian/sysvbanner.git,branch=master"}]'
curl -s -X POST -H 'Content-Type: application/json' http://127.0.0.1:9911/candidates \
  -d '[{"codebase": "sysvbanner", "campaign": "lintian-fixes", "publish-policy": "build-only"}]'
curl -s -X POST -H 'Content-Type: application/json' http://127.0.0.1:9911/schedule \
  -d '{"codebase": "sysvbanner", "campaign": "lintian-fixes"}'
```

## Monitoring

With `enable_monitoring: true` and `grafana_admin_password`, the control
host runs Prometheus, which scrapes the Janitor services' `/metrics`, and
Grafana. Prometheus also scrapes itself, Grafana, Caddy's request
metrics, the node exporter on every host (with each host's unit states,
below), Debian's PostgreSQL, Redis and blackbox exporters (the last
checks every health page, the workers' too), the Postfix exporter with
`enable_mta`, Garage, Jaeger and Alertmanager when they run, a
Pushgateway the worker pushes to after each run with
`enable_pushgateway`, and `prometheus_extra_scrape_configs`. Each
exporter can be turned off. Prometheus and Grafana listen on loopback
only:

```
ssh -L 3300:localhost:3300 -L 9090:localhost:9090 <ansible_user>@<control host>
```

then open `http://localhost:3300/` and log in as `admin`. Grafana reads
the password only on its first start.

Grafana opens on "Janitor: overview", which reads PostgreSQL directly.
Each service the host runs has a dashboard of its own (the runner,
publish, the site, the cupboard, the archive, the differ, the git and
bzr stores, auto-upload, the dependency server, the worker and the mail
filter), next to campaign progress, reviews, the hosts, PostgreSQL and
Redis, Gitea and Garage (Gitea's unit only: its own metrics need a token),
Postfix, and the apt cache, each when its
service or exporter runs. Panels whose exporter is turned off are left
out. All are provisioned read-only: to change one, edit
`roles/monitoring/files/dashboards/<name>.yml` and run the playbook
again.

On tiles and tables, green is fine, yellow often clears by itself, red
needs a fix, and blue is for information: a count, or a service at work.
Graphs use the same colours where a line stands for a result, a status
or errors. On the other graphs, the colours only tell the lines apart.

Data sources and limits: the service states (and their restarts,
memory, CPU and start and stop times, and the counts of crashed worker
runs and failed mail filter runs from the journal) come from a metrics
file each host writes every 30 seconds (`units.prom`, the service states
file, of `janitor-unit-metrics.timer`), and the run counts and the
pipeline counts over time from one the control host writes every minute
(`runs.prom`, the run counts file, of `janitor-run-metrics.timer`), both
read by the node exporter; with the apt cache, its transfer counts and
size come from a third file, written every minute. Tiles and bars that
show the current number of items in a pipeline stage read PostgreSQL
directly. An old, missing or unreadable file, or a node exporter that
does not answer, makes the panels that use them wrong or empty:
"Service state data age, per host and file" and "Node exporter answers,
per host" on the hosts' dashboard show which, and
ServiceStatesMissingOrOld fires. Without the node exporter there are no
service states and no change over the last hour, so the tiles show only
what the services' own metrics and health checks give.

Prometheus loads the alerting rules of the Janitor checkout's
`examples/janitor.rules`, and its jobs carry the names those rules
expect, such as `janitor.cupboard`. It also loads the playbook's own
rules (`roles/monitoring/templates/playbook.rules.j2`): failing health
checks and unreachable metrics, failed, inactive or restarting units,
old service states, crashed worker runs, a stuck chroot rebuild, the
mail filter, full or filling disks, out-of-memory kills, failing result
pushes, runs that ended early, held queue items, PostgreSQL, Redis and
Postfix, and a stuck runner. Firing alerts show on Prometheus's
`/alerts` page (`http://localhost:9090/alerts` through the tunnel).
With `enable_alertmanager: true`, Alertmanager on the control host's
loopback (port 9093) takes them, and `alertmanager_config`, in
Alertmanager's own format, says where they go: by default nowhere, so
they show on its page only. For example, by mail through a relay:

```
enable_alertmanager: true
alertmanager_config:
  route: {receiver: mail, group_by: [alertname, job]}
  receivers:
    - name: mail
      email_configs:
        - {to: you@example.com, from: janitor@example.com, smarthost: "smtp.example.com:587"}
```

## Upgrading

Run the playbook again. It checks out the newest commit of
`janitor_branch`, builds its images (or pulls them) and restarts each
service whose image changed.

The playbook loads the schema only into an empty database.

## Backing up

Running the playbook again makes everything else from your vars. Back
up the database and these directories on the host:

```
sudo -u postgres pg_dump -Fc janitor > janitor.dump
tar -C ~ -czf janitor-files.tar.gz janitor/data janitor/gnupg-archive .config/janitor-ssh
```

`janitor/gnupg-archive` holds the key the apt repository is signed with,
and `.config/janitor-ssh` the bot's SSH key.

## Trying it in a VM

`vagrant up` in the top folder of this repository makes one VM with the
libvirt provider and runs the playbook in it with the fake secrets of
`ansible/group_vars/vagrant.yml`. The site is then at
`https://192.0.2.10/`, with a self-signed certificate. The
`JANITOR_*` variables at the top of the Vagrantfile pick the checkout or
branch to deploy, pre-built images, the VM's size and address, and
`JANITOR_EXTRA_VARS_FILE` a YAML file of more variables, for example
`tests/deploy-test-vars.yml` to turn every optional part on.

The multi-host Vagrantfile splits the same playbook over a control VM
and two worker VMs:

```
VAGRANT_VAGRANTFILE=Vagrantfile.multi-host vagrant up
```

## Testing a change

Every static check CI runs is in one script. In the top folder, with
the tools in `.github/requirements-ci.txt` and the collections:

```
tests/lint.sh
```

It runs the SHA pin check of the actions, yamllint, ansible-lint
(production profile), the syntax check, the inventory, every template
rendered with every option off and on (`tests/render.yml`), the
Vagrantfiles, shellcheck, actionlint and zizmor.

`tests/e2e.sh <janitor_domain>`, run on a deployed control host as
`ansible_user`, checks the instance end to end: it queues a real
lintian-fixes run and a generic run of a Debian package (with Gitea,
its copy of sl, after pushing a change lintian-brush fixes), and checks
the build, the stores, the artifacts, the logs, the diff against the
control run, the apt archive (`apt-get update` against it in a fresh
container, with its key), the site and the cupboard, the login through
Gitea and a review, the change publish pushes into Gitea,
auto-upload, the dependency server, Prometheus's targets and rules,
every Grafana dashboard, Alertmanager, Jaeger, Garage, the apt cache
and the mail filter. With the DNS guard or the forge cache it then runs
`tests/e2e-dns-guard.sh` (the host and its containers ask the guard,
which blocks and passes the right names) and `tests/e2e-forge-cache.sh`
(the worker reaches GitHub and gitlab.com only through the cache, which
serves a second fetch itself, and a generic run of a codebase hosted on
GitHub clones through it).

Two test deploys run it, both with every optional part on
(`tests/deploy-test-vars.yml`), both deploying twice (the second run
must change nothing):

- `tests/deploy-test.sh [JANITOR_REF]` is CI's: it boots the Debian 13
  cloud image in QEMU with KVM and deploys into it over SSH, the way a
  real host is deployed. It needs `/dev/kvm`, `qemu-system-x86_64`,
  about 90 minutes and 30 GB of disk, and throws the VM away at the
  end.
- `tests/vagrant-test.sh [LOG_DIR]` does the same with `vagrant up`
  (ansible_local in the VM), and leaves the VM running.
