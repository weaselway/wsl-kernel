# wsl-kernel

Prepared WSL2 kernel trees and a builder for kernel modules that load into
the kernel WSL ships. Used by [dxgdrm](https://github.com/weaselway/dxgdrm)
and [weaselway](https://github.com/weaselway/weaselway).

WSL runs Microsoft's kernel, and it cannot be swapped without `kernel=` in
`.wslconfig`. A module only loads into it if it was built for the exact
release, against the same config and with the same compiler, because
`CONFIG_MODVERSIONS=y` checks symbol CRCs.

## Kernel releases

The flake has a tree for the kernel of every full WSL release from 3.0.1
on, and for the kernel of the newest WSL release if that is a pre-release.
Each tree exists for x86_64 and arm64. The release names end in
`-microsoft-standard-WSL2`; `uname -r` in any WSL distro shows the one you
run.

<!-- kernels:start -->
| Kernel | Shipped with |
|---|---|
| `6.18.40.1` | WSL 3.0.1 |
| `6.18.54.1` | WSL 3.0.3 |
| `6.18.58.1` | WSL 3.0.5 |
| `6.18.64.2` | WSL 3.1.0 (pre-release) |
<!-- kernels:end -->

WSL 2.7's `6.18.33.2` is missing on purpose: it lacks DRM helpers that
dxgdrm needs (dxgdrm ADR 0006).

## What the flake provides

- `packages.<system>.wsl-kernel-dev-<release>`: the `microsoft/WSL2-Linux-Kernel`
  tag of the release, configured with `conf/kernel-<release>.conf`, with
  `vmlinux` and `modules_prepare` built. The tree keeps `vmlinux.symvers`,
  headers, build files, tools and the sources in `moduleSources` in
  `flake.nix`; `vmlinux`, object files and all other sources are dropped.
  About 6 minutes to build; 121 MB each (130 MB for arm64), about 30 MB
  compressed.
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
- A target builds only if its sources are in `moduleSources`. To build
  another module, add its sources there; that changes every tree.
- Targets build against `vmlinux.symvers`, since `vmlinux` is gone. Targets
  that are only needed for their symbols (stock modules the new ones import
  from) can be built and left out of `install`. The external module links
  against `vmlinux.symvers` and every in-tree module built before it, also
  from a `preBuild`.
- Modules get no BTF (type information for BPF): BTF built against this
  tree would refer to the type IDs of a rebuilt `vmlinux`, not WSL's.

## Pinned nixpkgs

The output depends only on the kernel source, the config and kgcc. nixpkgs
provides build tools only, so it is pinned in `flake.lock` and consumers
should not override it with `follows`: a nixpkgs update would rebuild every
tree for nothing. Update it by hand when a tool needs it.

CI builds every tree on pushes to `main`, the x86_64 ones on x86_64 runners
and the arm64 ones on arm runners, and pushes them with kgcc to
[weaselway.cachix.org](https://weaselway.cachix.org), so dxgdrm and weaselway
download them instead of compiling.

## Updating the kernel list

```sh
nix shell nixpkgs#msitools -c ./update-kernels.py
```

[update-kernels.py](update-kernels.py) reads the WSL releases on GitHub and
the kernel each ships (`Microsoft.WSL.Kernel` in `packages.config`). It
brings [kernels.json](kernels.json), the configs in `conf/` and the table
above in line with the rule in [Kernel releases](#kernel-releases), and
prints what it changed. A daily workflow runs it and opens a pull request
when the list changes.

For a new kernel it takes both configs from the kernel images in the
release's MSIs, which embed them (`CONFIG_IKCONFIG`), and prefetches the
source hash. The in-tree `config-wsl` files of Microsoft's tags are not
used: they can lack options the shipped kernel has (6.18.58.1 lacks three
crypto modules, and 6.18.68.2 options that `olddefconfig` sets). Order and
`is not set` lines in the extracted configs can still differ from
`/proc/config.gz`, so the check compares set values only.
