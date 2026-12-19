# wsl-kernel

Prepared WSL2 kernel trees and a builder for kernel modules that load into
the kernel WSL ships. Used by [dxgdrm](https://github.com/weaselway/dxgdrm)
and [weaselway](https://github.com/weaselway/weaselway).

WSL runs Microsoft's kernel, and it cannot be swapped without `kernel=` in
`.wslconfig`. A module only loads into it if it was built for the exact
release, against the same config and with the same compiler, because
`CONFIG_MODVERSIONS=y` checks symbol CRCs.

## Kernel releases

The flake has a tree for each of these releases, on x86_64 and arm64. Each
release ends in `-microsoft-standard-WSL2`; `uname -r` in any WSL distro
shows the one you run.

| Kernel | Shipped with |
|---|---|
| `6.18.40.1` | WSL 3.0.1 |
| `6.18.54.1` | WSL 3.0.3 |
| `6.18.58.1` | WSL 3.0.5 |
| `6.18.64.2` | WSL 3.1.0 (pre-release) |
| `6.18.68.2` | no WSL release yet |

WSL 2.7's `6.18.33.2` is missing on purpose: it lacks DRM helpers that
dxgdrm needs (dxgdrm ADR 0006).

## What the flake provides

- `packages.<system>.wsl-kernel-dev-<release>`: the `microsoft/WSL2-Linux-Kernel`
  tag of the release, configured with `conf/kernel-<release>.conf`, with
  `vmlinux` and `modules_prepare` built. Object files are dropped; `vmlinux`
  keeps `.BTF` for module BTF. About 6 minutes and 1.8 GB each.
- `packages.<system>.kgcc`: the kernel.org crosstool gcc 13.2.0 and
  binutils 2.41 the WSL kernel is built with, in kernel.org's build for the
  host. A tree built on aarch64 has the same symbol CRCs as one built on
  x86_64 (checked for 6.18.58.1).
- `packages.<system>.wsl-kernel-dev-arm64-<release>` and `kgcc-arm64`: the
  same for the arm64 kernel that WSL runs on Windows on ARM, configured with
  `conf/arm64/kernel-<release>.conf`. CI builds and caches them on
  aarch64-linux only.
- `legacyPackages.<system>.mkModules`: builds modules for one release, see
  below. `mkModulesAll name f` calls it for every release and joins the
  results into one module root.
- `lib.releases`, `lib.latest` and `lib.kernelConfig <release>` (the path of
  the captured config). `lib.arm64` and `legacyPackages.<system>.arm64` have
  the same names for arm64.

## Checks

- The tree's configure phase fails if `olddefconfig` with kgcc changes any
  value of the captured config other than `PAHOLE_VERSION`, `CC_CAN_LINK`,
  `DEBUG_INFO_COMPRESSED_ZSTD` and `CC_HAS_MARCH_NATIVE`, none of which
  reach a CRC. A changed value means a toolchain mismatch.
- The install phase fails if `include/config/kernel.release` is not the
  release.
- `mkModules` fails if `config` changes options outside `allowed`, because
  the modules are loaded into a `vmlinux` built from the stock config.

## mkModules

```nix
wsl-kernel.legacyPackages.x86_64-linux.mkModules {
  pname = "wsl-bluetooth-modules";
  release = "6.18.54.1-microsoft-standard-WSL2";
  config = "-m RFKILL";               # scripts/config arguments
  allowed = "RFKILL(_[A-Z0-9_]+)?";   # ERE of option names config may change
  targets = [ "net/rfkill/rfkill.ko" ];
  install = [ "net/rfkill/rfkill.ko" ];
}
```

- `patches` are applied to the tree first.
- `external` is a source directory built with `M=` after the targets; its
  modules are named `M/<name>.ko` in `install`.
- Other attributes (`preBuild`, `postInstall`, ...) go to `mkDerivation`.
- The output is `lib/modules/<release>/extra/*.ko` with a `modules.dep`, so
  `modprobe -d $out <module>` loads a module and its dependencies from there.
  Debug info is stripped and paths into the tree are blanked, so the output
  does not reference the tree or kgcc.
- Targets build against `vmlinux.symvers`, since `vmlinux.o` is gone. Targets
  that are only needed for their symbols (stock modules the new ones import
  from) can be built and left out of `install`. The external module links
  against vmlinux and every in-tree module built before it, also from a
  `preBuild`.

## Pinned nixpkgs

The output depends only on the kernel source, the config and kgcc. nixpkgs
provides build tools only, so it is pinned in `flake.lock` and consumers
should not override it with `follows`: a nixpkgs update would rebuild every
tree for nothing. Update it by hand when a tool needs it.

CI builds every tree on pushes to `main`, the x86_64 ones on x86_64 runners
and the arm64 ones on arm runners, and pushes them with kgcc to
[weaselway.cachix.org](https://weaselway.cachix.org), so dxgdrm and weaselway
download them instead of compiling.

## Adding a kernel release

```sh
./add-kernel.sh                 # the newest linux-msft-wsl-* tag
./add-kernel.sh 6.18.54.1
./add-kernel.sh "$(uname -r)"   # the kernel this WSL runs
git add conf
```

It writes the configs to `conf/kernel-<release>.conf` and
`conf/arm64/kernel-<release>.conf` and adds the source hash to `kernels` in
[flake.nix](flake.nix). Add the release to the table in
[Kernel releases](#kernel-releases) yourself. Run inside WSL on that kernel, it takes
`/proc/config.gz` for that arch. Otherwise it takes the tag's
`arch/x86/configs/config-wsl` and `arch/arm64/configs/config-wsl-arm64`,
which can lack options the shipped kernel has (6.18.58.1 lacks three crypto
modules, and on arm64 two errata; 6.18.68.2 lacks `PERF_GUEST_MEDIATED_PMU`,
which `KVM_X86` selects). Order and `is not set` lines differ from
`/proc/config.gz`, so the check compares set values only.

Once a WSL release ships the kernel, name it in the table and replace the
in-tree configs with the shipped ones. The kernel image in WSL's MSI embeds its config, so this needs
no machine running it:

```sh
msiextract wsl.3.0.5.0.arm64.msi      # nix shell nixpkgs#msitools
<tree>/scripts/extract-ikconfig PFiles64/WSL/tools/kernel \
  > conf/arm64/kernel-6.18.58.1-microsoft-standard-WSL2.conf
```

`<tree>` is any kernel source tree, for example a built
`wsl-kernel-dev-arm64-<release>`. The x64 MSI's kernel embeds its config as
well, but the extraction is untested there.
