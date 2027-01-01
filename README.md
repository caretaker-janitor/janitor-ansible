# janitor-ansible

An Ansible playbook that deploys a [Janitor](https://github.com/janitor-team/janitor)
instance onto one Debian 13 host, with optional worker hosts. Every
service runs as a rootless podman container under systemd, next to
PostgreSQL, Redis and Caddy. Optional parts, each off by default:
auto-upload (with a local test target), the ognibuild dependency server,
a generic campaign, extra apt sources and packages for the sbuild
chroot, an apt cache, Gitea to publish to, S3 log storage (with a local
test Garage), tracing with Jaeger, the mail filter (with a local test
Postfix), Prometheus with Grafana (a dashboard for each service),
exporters, a Pushgateway and Alertmanager, a caching proxy between the
workers and GitHub and gitlab.com, and a DNS guard that keeps the hosts
away from the domains of a blocklist.

This is not part of the Janitor project and is not maintained by it.
Questions and bugs about this playbook go to this repository's issues,
not to Janitor's.

## Which Janitor it works with

The playbook clones Janitor from `janitor_repo` at `janitor_branch`
(by default https://github.com/janitor-team/janitor.git, `main`) and
builds or pulls its images. Janitor changes often, and this playbook is
updated by hand, so it can lag behind Janitor's main branch: a change to
a service's options, ports or images upstream can break a deploy until
the playbook catches up.

How it is checked: every push and pull request runs the static checks
of `tests/lint.sh` (`ansible-lint` with its production profile,
`yamllint`, the syntax check, every template rendered with every option
off and on, shellcheck, actionlint, zizmor and the actions' SHA pins).
Every change to the playbook also runs a test deploy into a fresh
Debian 13 VM with the latest images Janitor publishes and every optional
part on, runs the playbook again, which must change nothing, and then
`tests/e2e.sh`: a real lintian-fixes run and a generic run of a Debian
package, followed through the build, the stores, the logs, the diff,
the apt archive, the site, a review and the publish of the change into
the local Gitea, auto-upload and every other service. The same test
deploy runs every Monday against the head of Janitor's main branch. The
latest results:
https://github.com/caretaker-janitor/janitor-ansible/actions/workflows/deploy-test.yml

Last checked by hand against Janitor main
d168e29f83b817e9a1ef737c82c82425589509c1 (1 January 2027), with the
images Janitor published that day: a deploy into a Debian 13 VM with
`vagrant up` and every optional part on (`tests/vagrant-test.sh`), a
second run that changed nothing, and `tests/e2e.sh`: a lintian-fixes run
of sl and generic runs of python-wakeonlan and, through the forge
cache, of a codebase on GitHub, followed through every service, with
the DNS guard's and the forge cache's own checks. To deploy exactly that
version, set `janitor_branch` to that commit.

## Using it

On the machine you run it from you need `ansible-core` and the
collections in `ansible/requirements.yml`. Then, in `ansible/`:

```
ansible-galaxy collection install -r requirements.yml
# put your host into inventory.ini, write my-instance.yml with at least
# janitor_domain and janitor_github_org, and a secrets file outside the
# repository with janitor_db_password, worker_password and breezy_whoami
ansible-playbook site.yml -e @my-instance.yml -e @~/janitor-secrets.yml
```

[USAGE.md](USAGE.md) has the details: what the host needs, the
variables, several hosts, the optional parts, the forge cache and the
DNS guard, checking the services, monitoring, upgrading, backing up, a
test VM with Vagrant, and the tests. [WORKAROUNDS.md](WORKAROUNDS.md)
lists the defaults that work around problems upstream, and when each
goes. Every variable and its default is in
`ansible/group_vars/all.yml`.

## Licence

Copyright (C) 2026 Zainab Mehmut

This program is free software: you can redistribute it and/or modify it
under the terms of the GNU General Public License as published by the
Free Software Foundation, either version 3 of the License, or (at your
option) any later version, the same licence as Janitor. See
[LICENSE](LICENSE).
