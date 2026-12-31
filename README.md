# janitor-ansible

An Ansible playbook that deploys a [Janitor](https://github.com/janitor-team/janitor)
instance onto one Debian 13 host, with optional worker hosts. Every
service runs as a rootless podman container under systemd, next to
PostgreSQL, Redis and Caddy. Optional parts, each off by default:
auto-upload, the ognibuild dependency server, a generic campaign, extra
apt sources for the sbuild chroot, and Prometheus with Grafana.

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

How it is checked: every push and pull request runs the lint checks
(`ansible-lint`, `yamllint`, the syntax check and every template
rendered). Every change to the playbook also runs a test deploy into a
fresh Debian 13 VM with the latest images Janitor publishes, then runs
the playbook again, which must change nothing, and checks that every
service answers. The same test deploy runs every Monday against the
head of Janitor's main branch. The latest results:
https://github.com/caretaker-janitor/janitor-ansible/actions/workflows/deploy-test.yml

Last checked against Janitor main 5cc12fc1c8b9df03d7fad96b185040d78e96b15c
(28 December 2026): `ansible-playbook --syntax-check`, `ansible-lint` and
the Jinja templates. To deploy exactly that version, set
`janitor_branch` to that commit.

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
variables, checking the services, monitoring, upgrading, backing up,
and a test VM with Vagrant. Every variable and its default is in
`ansible/group_vars/all.yml`.

## Licence

Copyright (C) 2026 Zainab Mehmut

This program is free software: you can redistribute it and/or modify it
under the terms of the GNU General Public License as published by the
Free Software Foundation, either version 3 of the License, or (at your
option) any later version, the same licence as Janitor. See
[LICENSE](LICENSE).
