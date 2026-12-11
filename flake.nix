{
  description = "Prepared WSL2 kernel trees and a builder for modules that load into WSL's kernel";

  # Pinned on purpose and not meant to follow anyone's nixpkgs: the modules
  # depend only on the kernel source, its config and kgcc, so a nixpkgs bump
  # would rebuild the trees for nothing. Only build tools come from here.
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  };

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;

      forAllSystems =
        f: lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: f nixpkgs.legacyPackages.${system});

      # Every supported WSL kernel release. Each needs its captured config in
      # ./conf/kernel-<release>.conf and the hash of the matching
      # microsoft/WSL2-Linux-Kernel tag; add-kernel.sh adds both.
      kernels = {
        "6.18.40.1-microsoft-standard-WSL2" = "sha256-YMqq3RzXNPibwzckYboDChp2IrUQYauX7Zc0nE+CgMY=";
        "6.18.54.1-microsoft-standard-WSL2" = "sha256-iN6eWKJV20yGn2TPtLFxA4mI52G0dcO2zEOMJV1lfcs=";
        "6.18.58.1-microsoft-standard-WSL2" = "sha256-PWAyLZoaCXW7fjiLnAi4nTsHljt3EMPPxZrg89qTXpk=";
        "6.18.64.1-microsoft-standard-WSL2" = "sha256-pOEcY1/P1MImuIOCZEvqTuxv7B9rAWdqEDNYeulfim0=";
        "6.18.64.2-microsoft-standard-WSL2" = "sha256-gA9SDDMl1DiVseW1kQVEkHh9bslwHBtqmxyHvefaEbQ=";
      };

      # The architectures WSL ships kernels for: the kernel's ARCH, kernel.org's
      # target triple, a suffix for package names and where the configs are.
      # A release is built for a target when it has a config there.
      targets = {
        x86_64 = {
          arch = "x86_64";
          triple = "x86_64-linux";
          suffix = "";
          kernelConfig = release: ./conf + "/kernel-${release}.conf";
        };
        arm64 = {
          arch = "arm64";
          triple = "aarch64-linux";
          suffix = "-arm64";
          kernelConfig = release: ./conf/arm64 + "/kernel-${release}.conf";
        };
      };

      releasesOf =
        target:
        lib.filter (release: builtins.pathExists (target.kernelConfig release)) (lib.attrNames kernels);

      # The newest release, for dev shells and the unqualified names.
      latestOf = target: lib.last (lib.sort lib.versionOlder (releasesOf target));

      # The compiler the shipped WSL kernels are built with: a vanilla gcc
      # 13.2.0 from kernel.org. MODVERSIONS CRCs depend on it, so this is what
      # makes a module loadable.
      kgccVersion = "13.2.0";

      # kernel.org's builds of it, by the host they run on and the target.
      kgccHashes = {
        x86_64.x86_64-linux = "sha256-Lxl1SWoVIA8qrvTgmYxTC7y6bKI3KFvnbwMAh9pWP7Y=";
        x86_64.aarch64-linux = "sha256-bv16xsQMnMLtyHHsme8ndGy/ZYJlozNORI1jrHEXQMQ=";
        arm64.x86_64-linux = "sha256-1xefdl90GZvKurHNU7R2KFYNvte+I5sjFe+P6HMb7t0=";
        arm64.aarch64-linux = "sha256-05nG92KqpdxSai4C5IxwfvM/W9b04pzA4VpcZS14kAg=";
      };

      perSystem =
        pkgs: target:
        let
          # kernel.org names the host arm64 where Nix says aarch64.
          kgccHost = if pkgs.stdenv.hostPlatform.isx86_64 then "x86_64" else "arm64";
          inherit (target) triple;
          releases = releasesOf target;

          kgcc = pkgs.stdenv.mkDerivation {
            pname = "kgcc${target.suffix}";
            version = kgccVersion;

            src = pkgs.fetchurl {
              url = "https://mirrors.edge.kernel.org/pub/tools/crosstool/files/bin/${kgccHost}/${kgccVersion}/${kgccHost}-gcc-${kgccVersion}-nolibc-${triple}.tar.xz";
              hash = kgccHashes.${kgccHost}.${triple};
            };

            # Drops the archive's gcc-<version>-nolibc/<triple>/ prefix; gcc
            # finds its libexec relative to argv[0].
            unpackPhase = ''
              mkdir -p $out
              tar -xJf $src -C $out --strip-components=2
            '';

            # The binaries want the FHS loader path. Rather than
            # patchelf them, each executable becomes a script running the
            # original through nixpkgs' loader: a patchelf'd non-PIE binary
            # gets a load segment below 0x400000, which qemu-user cannot map
            # on a 16K-page host (Apple silicon), and that is where this gets
            # built under emulation. --argv0 keeps gcc's relative lookup of
            # cc1, as and friends pointing at the wrappers.
            installPhase =
              let
                loader = pkgs.stdenv.cc.bintools.dynamicLinker;
                libPath = lib.makeLibraryPath [
                  pkgs.glibc
                  pkgs.zstd
                  pkgs.zlib
                  pkgs.stdenv.cc.cc.lib
                ];
              in
              ''
                runHook preInstall
                find $out -type f -executable ! -name '*.so*' -print0 | while IFS= read -r -d "" f; do
                  isELF "$f" || continue
                  dir="$(dirname "$f")"
                  real=".$(basename "$f")-wrapped"
                  mv "$f" "$dir/$real"
                  printf '#!%s\nexec %s --argv0 "$0" --library-path %s "%s/%s" "$@"\n' \
                    "${pkgs.runtimeShell}" "${loader}" "${libPath}" "$dir" "$real" > "$f"
                  chmod +x "$f"
                done
                # gcc names itself after argv[0] in --version, which the kernel
                # records as CONFIG_CC_VERSION_TEXT. The WSL kernel's says
                # plain "gcc (GCC) 13.2.0".
                ln -s ${triple}-gcc $out/bin/gcc
                runHook postInstall
              '';

            dontConfigure = true;
            dontBuild = true;
            dontStrip = true;
            dontPatchELF = true;

            doInstallCheck = true;
            installCheckPhase = ''
              $out/bin/${triple}-gcc --version | head -n1 | grep -qx '${triple}-gcc (GCC) ${kgccVersion}'
              echo 'int f(void) { return 0; }' > t.c
              $out/bin/${triple}-gcc -O2 -c t.c -o t.o
            '';
          };

          # Tools kbuild runs on the build machine (scripts/, objtool,
          # resolve_btfids, sign-file, pahole for BTF). The target compiler and
          # binutils come from kgcc, which ships binutils 2.41 -- the same
          # version the WSL kernel records in CONFIG_LD_VERSION.
          crossCompile = "${kgcc}/bin/${triple}-";
          kcc = "${kgcc}/bin/gcc";

          kbuildTools = with pkgs; [
            bc
            bison
            flex
            perl
            python3
            cpio
            kmod
            pahole
            elfutils
            openssl
            zlib
            zstd
            gmp
            libmpc
          ];

          # Kbuild reads ARCH and CROSS_COMPILE from the environment; dxgdrm's
          # Makefile takes KGCC and passes it as CC.
          kbuildEnv = {
            ARCH = target.arch;
            CROSS_COMPILE = crossCompile;
            KGCC = kcc;
          };

          # LOCALVERSION= keeps setlocalversion from appending "+".
          makeFlags = [
            "ARCH=${target.arch}"
            "CROSS_COMPILE=${crossCompile}"
            "CC=${kcc}"
            "LOCALVERSION="
          ];

          # The WSL kernel tree prepared as far as a module build needs it.
          # vmlinux is built (not just modules_prepare) for the MODVERSIONS
          # CRCs, and kept so modules get BTF.
          mkKernelDev =
            release: hash:
            let
              version = builtins.head (lib.splitString "-" release);
              config = target.kernelConfig release;
            in
            pkgs.stdenv.mkDerivation (
              kbuildEnv
              // {
                pname = "wsl-kernel-dev${target.suffix}";
                inherit version makeFlags;

                src = pkgs.fetchFromGitHub {
                  owner = "microsoft";
                  repo = "WSL2-Linux-Kernel";
                  tag = "linux-msft-wsl-${version}";
                  inherit hash;
                };

                nativeBuildInputs = kbuildTools;

                # The kernel sets its own flags; nix's hardening wrappers only
                # get in the way.
                hardeningDisable = [ "all" ];
                enableParallelBuilding = true;

                postPatch = ''
                  patchShebangs scripts tools
                '';

                # olddefconfig rewrites the compiler-derived options
                # (CC_VERSION_TEXT, GCC_VERSION, AS_/LD_VERSION, CC_HAS_*, ...)
                # from the toolchain it finds. With the kernel's own toolchain
                # only these may change, none of which reach a CRC:
                #   - the header comment, which names ARCH;
                #   - PAHOLE_VERSION, which only affects BTF;
                #   - CC_CAN_LINK, lost because kgcc has no libc. It gates
                #     userspace test programs only.
                #   - DEBUG_INFO_COMPRESSED_ZSTD, unavailable because kgcc's
                #     -gz=zstd probe fails. Debug info compression only.
                #   - CC_HAS_MARCH_NATIVE, lost when kgcc cross-compiles. It
                #     only gates X86_NATIVE_CPU, which the WSL kernel leaves off.
                # Anything else means the CRCs may not match either, so stop
                # here rather than after the vmlinux build.
                #
                # Only set values are compared, sorted: a config taken from the
                # tree (add-kernel.sh) is not olddefconfig'd, so its order and
                # "is not set" lines differ from /proc/config.gz, its values not.
                configurePhase = ''
                  runHook preConfigure
                  cp ${config} .config
                  make $makeFlags olddefconfig
                  values() {
                    grep '^CONFIG_' "$1" | grep -vE '^CONFIG_(PAHOLE_VERSION|CC_CAN_LINK|DEBUG_INFO_COMPRESSED_ZSTD|CC_HAS_MARCH_NATIVE)=' | sort
                  }
                  if ! diff -u <(values ${config}) <(values .config); then
                    echo "the prepared .config differs from ${config}; modules would not load" >&2
                    exit 1
                  fi
                  runHook postConfigure
                '';

                buildFlags = [
                  "vmlinux"
                  "modules_prepare"
                ];

                postBuild = ''
                  cp vmlinux.symvers Module.symvers
                '';

                installPhase = ''
                  runHook preInstall

                  built_release="$(cat include/config/kernel.release)"
                  if [ "$built_release" != "${release}" ]; then
                    echo "prepared tree reports '$built_release', expected '${release}'" >&2
                    exit 1
                  fi

                  # Object files are only needed to link vmlinux; drop them to
                  # keep the store path small. scripts/ and tools/ keep theirs.
                  find . -path ./scripts -prune -o -path ./tools -prune -o \
                    \( -name '*.o' -o -name '*.a' -o -name '.*.cmd' \) -type f -print0 \
                    | xargs -0 rm -f
                  rm -rf .git .tmp_vmlinux* vmlinux.unstripped

                  # Module BTF is generated against vmlinux's .BTF section, which
                  # --strip-debug leaves alone; the DWARF is most of its size.
                  ${crossCompile}objcopy --strip-debug vmlinux

                  mkdir -p $out
                  cp -a . $out/

                  runHook postInstall
                '';

                dontFixup = true;
              }
            );

          kernelDevs = lib.mapAttrs mkKernelDev (lib.getAttrs releases kernels);

          # Builds modules for one release in a writable copy of its prepared
          # tree. vmlinux is not rebuilt: the modules are loaded into the
          # kernel WSL ships, so the config may only change where `allowed`
          # says, and the build fails otherwise.
          #
          #   release   kernel release, a key of `kernels`
          #   patches   applied to the tree, e.g. to make a bool a tristate
          #   config    arguments to scripts/config, e.g. "-m RFKILL"
          #   allowed   ERE for the option names `config` may change
          #   targets   in-tree .ko targets to build, relative to the tree
          #   external  source directory built with M= after the targets
          #   install   .ko files to ship: tree-relative, or "M/x.ko" for the
          #             external module. They land in lib/modules/<release>/extra
          #             with a modules.dep, for `modprobe -d $out`.
          #
          # Other attributes go to mkDerivation, e.g. postInstall or preBuild.
          mkModules =
            {
              release,
              patches ? [ ],
              config ? "",
              allowed ? null,
              targets ? [ ],
              external ? null,
              install,
              ...
            }@args:
            let
              kernelDev = kernelDevs.${release};
            in
            assert lib.assertMsg (config == "" || allowed != null) "mkModules: config needs allowed";
            pkgs.stdenv.mkDerivation (
              kbuildEnv
              // removeAttrs args [
                "release"
                "config"
                "allowed"
                "targets"
                "external"
                "install"
              ]
              // {
                version = args.version or release;
                src = kernelDev;
                inherit patches makeFlags;

                nativeBuildInputs = kbuildTools ++ [ pkgs.removeReferencesTo ] ++ (args.nativeBuildInputs or [ ]);

                hardeningDisable = [ "all" ];
                enableParallelBuilding = true;

                # In-tree modpost takes vmlinux's exports from vmlinux.o, which
                # the prepared tree no longer has; vmlinux.symvers holds the
                # same CRCs.
                postPatch = ''
                  substituteInPlace scripts/Makefile.modpost \
                    --replace-fail 'missing-input := vmlinux.o' 'modpost-args += -i vmlinux.symvers'
                  ${args.postPatch or ""}
                '';

                configurePhase = ''
                  runHook preConfigure
                  ${lib.optionalString (config != "") ''
                    cp .config .config.prepared
                    scripts/config ${config}
                    make $makeFlags olddefconfig
                    changed="$(diff <(grep '^CONFIG_' .config.prepared) <(grep '^CONFIG_' .config) \
                      | grep '^[<>]' | grep -vE '^> CONFIG_(${allowed})=' || true)"
                    if [ -n "$changed" ]; then
                      echo "the config changed outside '${allowed}':" >&2
                      echo "$changed" >&2
                      exit 1
                    fi
                  ''}
                  runHook postConfigure
                '';

                # Without vmlinux.o, in-tree modpost writes the new modules'
                # exports to modules-only.symvers (also from a preBuild);
                # external modules need those and vmlinux's in Module.symvers.
                buildPhase = ''
                  runHook preBuild
                  ${lib.optionalString (targets != [ ]) ''
                    make $makeFlags -j$NIX_BUILD_CORES ${toString targets}
                  ''}
                  touch modules-only.symvers
                  sort -u -o Module.symvers Module.symvers vmlinux.symvers modules-only.symvers
                  ${lib.optionalString (external != null) ''
                    cp -r ${external} M
                    chmod -R u+w M
                    make $makeFlags -j$NIX_BUILD_CORES M=$PWD/M modules
                  ''}
                  runHook postBuild
                '';

                # The modules carry paths into the tree: in their debug info,
                # and as __FILE__ strings from WARN()s in inline headers. Left
                # in, Nix counts the whole tree (and kgcc through it) as a
                # runtime dependency. The debug info goes (.BTF stays), the
                # strings get their store hash blanked.
                installPhase = ''
                  runHook preInstall
                  for ko in ${toString install}; do
                    ${crossCompile}objcopy --strip-debug $ko
                    remove-references-to -t ${kernelDev} -t ${kgcc} $ko
                    install -Dm644 $ko $out/lib/modules/${release}/extra/$(basename $ko)
                  done
                  depmod -b $out ${release}
                  runHook postInstall
                '';

                disallowedReferences =
                  args.disallowedReferences or [
                    kernelDev
                    kgcc
                  ];

                dontFixup = true;
              }
            );

          # mkModules for every release, joined into one module root; the
          # loader picks lib/modules/$(uname -r).
          mkModulesAll =
            name: f:
            pkgs.symlinkJoin {
              inherit name;
              paths = map (release: mkModules (f release)) releases;
            };
        in
        {
          inherit
            kernelDevs
            mkModules
            mkModulesAll
            kbuildTools
            kbuildEnv
            kgcc
            ;
        };
    in
    {
      lib = {
        releases = releasesOf targets.x86_64;
        latest = latestOf targets.x86_64;
        inherit (targets.x86_64) kernelConfig;
        arm64 = {
          releases = releasesOf targets.arm64;
          latest = latestOf targets.arm64;
          inherit (targets.arm64) kernelConfig;
        };
      };

      # Functions and the kbuild environment, per build system, for x86_64
      # kernels and under `arm64` for arm64 kernels.
      legacyPackages = forAllSystems (
        pkgs: perSystem pkgs targets.x86_64 // { arm64 = perSystem pkgs targets.arm64; }
      );

      # wsl-kernel-dev-<release> and kgcc for x86_64 kernels,
      # wsl-kernel-dev-arm64-<release> and kgcc-arm64 for arm64 kernels.
      packages = forAllSystems (
        pkgs:
        let
          forTarget =
            target:
            let
              s = perSystem pkgs target;
              name = "wsl-kernel-dev${target.suffix}";
            in
            lib.mapAttrs' (release: drv: lib.nameValuePair "${name}-${release}" drv) s.kernelDevs
            // {
              "kgcc${target.suffix}" = s.kgcc;
              ${name} = s.kernelDevs.${latestOf target};
            };
        in
        forTarget targets.x86_64
        // forTarget targets.arm64
        // {
          default = (perSystem pkgs targets.x86_64).kernelDevs.${latestOf targets.x86_64};
        }
      );
    };
}
