# SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: CC-BY-SA-4.0
-->

# Scripts

This directory contains maintenance and development helpers, plus the launcher
used by the Nix-built Orin flash closure artifacts.

## Orin flash closure artifacts

Each Orin `-flash-script` and `-flash-qspi` package has a matching `-closure`
package. For example, the following package contains the closure for the NX
debug `-flash-qspi` output:

Build it on x86_64 with:

```bash
nix build .#nvidia-jetson-orin-nx-debug-from-x86_64-flash-qspi-closure
```

The corresponding `-flash-script-closure` output packages the regular flash
script. Each result directory contains `flash-closure.tar.gz` and the matching
`launcher.sh`. Keep both files together when publishing or downloading the
artifact. Run `./result/launcher.sh` to extract the adjacent archive into a
temporary runtime and start that specific flasher. The Linux host needs `bash`,
`tar`, `gzip`, `sudo`, and mount support.

Each closure is a regular Nix package output and can be selected by release
jobs for publication to the project's artifact or OCI storage. The flasher
closure and launcher are pinned together by the Nix derivation, so release
testing and customer downloads can use the same build result.

`port.sh` is a convenience wrapper for building one of these Nix outputs and
copying its archive and launcher to a local directory. Pass a different closure
flake installable as its second argument to select another target.

## Other scripts

- `update-npm-deps-hash.sh`: Automatically updates the `npmDepsHash` in
  `/docs/default.nix` when Dependabot updates the documentation dependencies.
- `test-update-npm-deps-hash.sh`: Validates the npm dependency hash update
  functionality.
- `dev-container.sh`, `dev-vm.sh`, and `ubuntu-setup.sh`: Development setup
  helpers.

## NPM Dependencies Hash Automation

When Dependabot creates a PR to update npm dependencies in `/docs/package.json`
or `/docs/package-lock.json`, the GitHub workflow
`.github/workflows/update-npm-deps-hash.yml` automatically:

1. Detects the Dependabot PR.
2. Runs the update script, which attempts to build the documentation, extracts
   the correct hash from the Nix build error, updates `/docs/default.nix`, and
   verifies the build with the new hash.
3. Commits and pushes the updated `default.nix` to the same PR.

## Testing

Run the test script to validate the npm dependency hash automation:

```bash
./scripts/test-update-npm-deps-hash.sh
```
