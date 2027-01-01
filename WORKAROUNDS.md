# Workarounds for upstream problems

As of 1 January 2027, three defaults in `ansible/group_vars/all.yml`
work around problems in what Janitor publishes or in Debian. Without
them, a deploy of Janitor's main branch with the images Janitor
publishes (`use_prebuilt_images: true`) does not work. Each stays on by
default until its problem is fixed upstream.

Once one is fixed, the workaround is taken out of the commit that added
it, and the history of this repository is rewritten and force-pushed,
so that it never has to be carried again. Until then, each can be turned
off with the variable below.

| Variable and default | Added by the commit | The problem | Fixed when |
| --- | --- | --- | --- |
| `janitor_prebuilt_image_of: {cupboard: site}` | "Take the cupboard from the site image with use_prebuilt_images" | Janitor's CI builds a cupboard image, but `ghcr.io/jelmer/janitor/cupboard` cannot be pulled without logging in ("unauthorized"). The site image has the same Python package, with `janitor-cupboard`. | `podman pull ghcr.io/jelmer/janitor/cupboard:latest` works without a login. Then the default becomes `{}`. |
| `janitor_derived_images: {publish: [python3-breezy]}` | "Derive service images with packages from unstable, Breezy for publish" | The publish image has Breezy 3.3.22 from Debian testing, which fails every forge lookup with launchpadlib 2.3 (a TypeError), so the publisher stops at its first loop: https://github.com/janitor-team/janitor/issues/2742 and https://github.com/breezy-team/breezyshim/issues/424. Breezy 3.3.26, in unstable, has the fix. | The published publish image has Breezy 3.3.26 or newer: `podman run --rm --entrypoint python3 ghcr.io/jelmer/janitor/publish:latest -c 'import breezy; print(breezy.__version__)'`. Then the default becomes `{}`. |
| `janitor_worker_remote_apt_workaround: true` | "Work around brz-debian's double RemoteApt exit in the worker image" | brz-debian 2.8.81, in the worker image, leaves its RemoteApt twice, and the second exit removes a directory the first already removed, so the worker panics on every Debian build that reads an apt repository: https://bugs.debian.org/1157669, fixed in breezy-debian but not yet in a Debian upload. | The worker image's `/usr/lib/python3/dist-packages/breezy/plugins/debian/apt_repo.py` no longer has the line `        shutil.rmtree(self._rootdir)` (the derived image's change then already does nothing), and a lintian-fixes run in `tests/e2e.sh` succeeds with the variable set to false. Then the variable and its step in the derived worker image go. |

Each check needs only the published images. `tests/e2e.sh` in a test
deploy with the workaround turned off is the last word: every check must
still pass.
