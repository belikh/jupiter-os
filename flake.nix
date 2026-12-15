{
  description = "Jupiter OS";

  # Deliberately minimal input set. The previous tree (see the master branch)
  # pulled in chaotic-nyx, home-manager, deploy-rs, terranix and a
  # private ha-linux-agent flake for every host, which made a clean build
  # effectively impossible (uncached CachyOS kernels, microarch-tuned
  # closures, unfetchable inputs). Each input below is required by amalthea
  # itself; new inputs are added only when the machine that needs them is
  # brought up.
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    # Declarative partitioning (ZFS-on-root layouts in modules/storage/zfs-profiles.nix)
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Erase-your-darlings root (modules/core/impermanence.nix)
    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Secrets management (sops + age)
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Home Assistant companion agent
    ha-linux-agent = {
      url = "github:belikh/ha-linux-agent";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # suno-web — browser UI over the Suno archive europa mirrors (search,
    # metadata filters, persona browsing, the clip derivation graph,
    # playlists, playback). Justified by a registered host that uses it:
    # europa enables jupiter.services.sunoWeb. Lives in its own repository
    # rather than in-tree because it is a general-purpose browser for any
    # Suno archive, not fleet-specific config; jupiter-os keeps only the
    # service module (modules/services/suno-web.nix) that wires it into a
    # host. Stdlib-only Go, so it substitutes clean on europa's bdver4-tuned
    # closure.
    suno-web = {
      url = "github:belikh/suno-web";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Toshiba TCxWave 6140-E45 hardware tools, safe per-interface udev rules,
    # and NixOS module (RAPL unlock, NCT6793D HWM/dual-backlight, ATmega168P
    # control panel, 2x20 customer LCD + CGRAM, MSR, EEPROM VPD/WMI). Justified
    # by all 4 kiosk hosts via modules/desktop/tcxwave-kiosk.nix.
    toshiba-tcxwave-tools = {
      url = "github:belikh/toshiba-tcxwave-tools";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      disko,
      impermanence,
      sops-nix,
      ha-linux-agent,
      suno-web,
      toshiba-tcxwave-tools,
      ...
    }:
    let
      # Inject flake-provided modules via a lexical closure rather than
      # specialArgs, so host files stay plain NixOS modules. extraModules
      # lets a specific host pick up something only computable here (e.g.
      # europa's pxeModule below, which reads another host's build output) —
      # `[ ]` for every host that doesn't need one.
      mkHost =
        hostPath: extraModules:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            (
              { ... }:
              {
                imports = [
                  sops-nix.nixosModules.sops
                  impermanence.nixosModules.impermanence
                  disko.nixosModules.disko
                  ha-linux-agent.nixosModules.default
                  toshiba-tcxwave-tools.nixosModules.default
                ];
              }
            )
            # REMOVED 2026-08-13: a fleet-wide overlay that rewrote
            # stdenv.mkDerivation to force doCheck/doInstallCheck = false on
            # EVERY derivation. Do not re-add it.
            #
            # doCheck is part of the derivation, so forcing it changed the
            # output hash of every package nixpkgs ships with doCheck = true,
            # and of everything downstream of those — which is nearly the whole
            # closure, since zlib is one of them. cache.nixos.org has the
            # upstream hashes and never had ours. Isolated at the same locked
            # nixpkgs rev, with the overlay as the only variable:
            #
            #   plain nixpkgs zlib : /nix/store/fkcbg2c1w29jr5yp9awai9w3v1wvxdk9-zlib-1.3.2
            #   + this overlay     : /nix/store/06jg037flvplksig8n08infallylhlhq-zlib-1.3.2
            #
            # Measured on europa's toplevel (`nix build --dry-run`), overlay
            # present vs absent, nothing else changed:
            #
            #   with    2244 derivations to build, 1942 paths to fetch (9.9 GiB)
            #   without   70 derivations to build,  896 paths to fetch (2.4 GiB)
            #
            # So it took the ENTIRE fleet off cache.nixos.org — including the
            # 7.6GB kiosks, which OOM on heavy local builds, and it is why the
            # CI→Harmonia push was load-bearing for untuned hosts too.
            #
            # It began as one-off overrides for genuinely flaky checkPhases
            # (bmake's `deptgt-interrupt` racing a SIGINT under load;
            # perl5Packages.Test2Harness's `t/integration/preload.t`; zlib's
            # ./minigzip64 taking SIGILL when CI built gccarch-tuned code on
            # heterogeneous Azure runners and then EXECUTED it) and got
            # generalised. Generalising inverted it: a package that substitutes
            # from cache.nixos.org never runs its checkPhase locally at all, so
            # the overlay was itself the cause of the local rebuilds whose
            # flaky tests it existed to suppress.
            #
            # If a specific package flakes again, override that package —
            # `bmake = prev.bmake.overrideAttrs { doCheck = false; };` — which
            # costs one package's cache hit instead of all of them. The SIGILL
            # case additionally requires microarch tuning to be on; it is
            # currently off for europa and callisto.
            {
              nixpkgs.overlays = [
                # (A crush-specific Go overlay lived here until 2026-09-17;
                # crush was then removed from the fleet entirely, so no
                # per-package Go override is needed here any more.)
                (final: prev: {
                  # nixpkgs 2026-09-16 removed the `buildGo125Module` alias
                  # (Go 1.25 is EOL), but sops-nix — newest commit is
                  # 2026-09-09 — still calls it, so sops-install-secrets
                  # throws at eval. Alias it to the current builder. The
                  # override is scoped in effect: nixpkgs itself no longer
                  # references the name, so only sops-nix is affected. Drop
                  # this the moment sops-nix moves to buildGoModule.
                  buildGo125Module = prev.buildGoModule;
                })
              ];
            }
            hostPath
          ]
          ++ extraModules;
        };

      # The PXE server lives on europa (see hosts/europa/configuration.nix for
      # why it's here and not ganymede), but europa's system closure must NOT
      # reference callisto's. Building/evaluating europa used to drag
      # callisto's entire (skylake-tuned) kernel + initrd + toplevel in
      # through the TFTP root; the netboot chain is therefore split in two:
      #
      #   pxeTftpRoot        — ipxe.efi + undionly.kpxe. Static, callisto-free,
      #                        lives IN europa's closure, served over TFTP.
      #   pxeNetbootAssets   — boot.ipxe + bzImage + initrd. Derived from
      #                        callisto, deliberately NOT in europa's closure;
      #                        published out-of-band into jupiter.pxe.assetsDir
      #                        (see modules/network/pxe-server.nix) and served
      #                        over HTTP.
      #
      # The cmdLine's `init=` points the booting kernel at its closure's init —
      # this is the standard switch_root target on every NixOS boot path
      # (disk, netboot, or iSCSI-root alike), not a kexec-specific trick:
      # once stage-1 finds and mounts the real root (over iSCSI now, see
      # hosts/callisto/configuration.nix), it switch_roots into whatever
      # init= names. It is kept (rather than letting stage-1 default to
      # /nix/var/nix/profiles/system/init) precisely because it pins the
      # served kernel/initrd and the userland they boot to ONE generation —
      # which is also why the assets must be published AFTER callisto has
      # switched to that generation, so the path exists on callisto's own
      # iSCSI root. See docs/callisto-iscsi-root-provisioning.md.
      #
      # Built with the PLAIN untuned nixpkgs.legacyPackages, not europa's own
      # (gccarch-x86-64-v3-tuned) `pkgs` — see modules/network/pxe-server.nix's
      # comment for why that distinction is load-bearing here.
      untunedPkgs = nixpkgs.legacyPackages.x86_64-linux;

      callistoConfig = self.nixosConfigurations.callisto.config;
      callistoBuild = callistoConfig.system.build;
      # `ip=dhcp`: belt-and-suspenders for the classic (non-systemd) stage-1
      # initrd's DHCP client — boot.iscsi-initiator forces
      # boot.initrd.network.enable = true (see hosts/callisto/configuration.nix),
      # which brings up initrd networking generically, but doesn't itself
      # guarantee DHCP fires with no explicit `ip=` kernel param. iSCSI
      # login can't reach the portal without an address first, so this is
      # cheap insurance rather than an assumption.
      # The cmdLine's `init=` pins the served kernel/initrd and the userland
      # they boot to ONE generation. callisto builds these assets itself
      # (`systemctl start jupiter-pxe-publish` on callisto, see
      # modules/network/pxe-publish.nix), so the toplevel is already in its
      # store when they are published. Serving a toplevel that is not on
      # callisto's iSCSI root fails stage 1 with "stage 2 init script not
      # found" (2026-09-06).
      # NOTE: stage-1 defaults to /init when init= is absent, and
      # callisto's root has no /init — init= must never be omitted here.
      callistoCmdLine = "init=${callistoBuild.toplevel}/init loglevel=4 ip=dhcp ${toString callistoConfig.boot.kernelParams}";
      # Keep in sync with modules/network/fleet.nix's
      # jupiter.fleet.addresses.europa (this is flake-output scope, before any
      # NixOS module exists to read the option from).
      europaLanIp = "10.1.1.2";
      europaPxeHttpPort = 8082; # keep in sync with jupiter.pxe.httpPort default
      # Embedded script is a STATIC chainload to a fixed URL (europaLanIp +
      # port never change) — it must NOT reference callistoCmdLine/toplevel,
      # or every callisto closure change forces a full iPXE recompile (the
      # cross-compile cost pxe-server.nix's header warns about). The actual
      # per-build kernel cmdline lives in bootIpxeScript below, a plain text
      # file fetched at runtime, so only that (trivial, no-compile) file
      # changes when callisto's closure changes — ipxe.efi/undionly.kpxe
      # build once and stay cached indefinitely.
      chainScript = untunedPkgs.writeText "chain.ipxe" ''
        #!ipxe
        chain http://${europaLanIp}:${toString europaPxeHttpPort}/boot.ipxe
      '';
      ipxeBoot = untunedPkgs.ipxe.override { embedScript = chainScript; };
      bootIpxeScript = untunedPkgs.writeText "boot.ipxe" ''
        #!ipxe
        kernel http://${europaLanIp}:${toString europaPxeHttpPort}/bzImage ${callistoCmdLine}
        initrd http://${europaLanIp}:${toString europaPxeHttpPort}/initrd
        boot
      '';
      # TFTP root: the chainload binaries only. Nothing here reaches callisto,
      # so europa's closure stays callisto-free — verify with
      #   nix why-depends --derivation \
      #     .#nixosConfigurations.europa.config.system.build.toplevel \
      #     .#nixosConfigurations.callisto.config.system.build.toplevel
      pxeTftpRoot = untunedPkgs.linkFarm "pxe-tftproot" [
        {
          name = "ipxe.efi";
          path = "${ipxeBoot}/ipxe.efi";
        }
        {
          name = "undionly.kpxe";
          path = "${ipxeBoot}/undionly.kpxe";
        }
      ];
      # HTTP-served half — the callisto-derived files. Published into
      # jupiter.pxe.assetsDir by callisto's jupiter-pxe-publish.service, NOT wired into
      # any host's config: a store-path reference from europa is exactly the
      # coupling this split exists to remove.
      pxeNetbootAssets = untunedPkgs.linkFarm "pxe-netboot-assets" [
        {
          name = "boot.ipxe";
          path = bootIpxeScript;
        }
        {
          name = "bzImage";
          path = "${callistoBuild.kernel}/bzImage";
        }
        {
          name = "initrd";
          path = "${callistoBuild.initialRamdisk}/initrd";
        }
      ];
      pxeModule = { ... }: {
        jupiter.pxe = {
          enable = true;
          root = pxeTftpRoot;
          httpPort = europaPxeHttpPort;
        };
      };

      # Hand europa the suno-web package from the flake input. Same lexical
      # closure pattern as pxeModule above: modules/services/suno-web.nix
      # declares a `package` option and stays a plain NixOS module, and the
      # input never leaks into hosts that don't use it.
      sunoWebModule = { ... }: {
        jupiter.services.sunoWeb.package = suno-web.packages.x86_64-linux.suno-web;
      };

    in
    {
      nixosConfigurations = {
        # TCx Wave dashboard kiosks — 4 identical units, one per room. Each is
        # its own host (own hostName/hostId/dashboard URL) since they can't
        # share an identity; the shared hardware tuning lives in
        # modules/services/tcxwave-power-tuning.nix and the shared kiosk
        # session in modules/desktop/dashboard-kiosk.nix. amalthea is the
        # bootstrap host and the canonical template; the others are clones.
        amalthea = mkHost ./hosts/amalthea/configuration.nix [ ]; # jupiter-bedroom
        metis = mkHost ./hosts/metis/configuration.nix [ ]; # kitchen
        adrastea = mkHost ./hosts/adrastea/configuration.nix [ ]; # office
        thebe = mkHost ./hosts/thebe/configuration.nix [ ]; # robbie-room

        # HPE MicroServer Gen10 — the ZFS NAS and data hub. Phase 1 untuned
        # bootstrap from cache.nixos.org (stock kernel, no microarch); Phase 2
        # switches to a bdver4-tuned closure served from Harmonia.
        # Also runs the PXE server for callisto (see
        # hosts/europa/configuration.nix) — ganymede's role in the old design,
        # moved here since ganymede isn't registered yet.
        europa = mkHost ./hosts/europa/configuration.nix [
          pxeModule
          sunoWebModule
        ]; # NAS + data hub

        # No-local-disk compute node, PXE-booted from europa with root over
        # iSCSI (europa's tank/services/callisto-root zvol) — the fleet's
        # shared Nix remote builder (i5, 64GB RAM). See
        # hosts/callisto/configuration.nix and
        # docs/callisto-iscsi-root-provisioning.md (live at 10.1.1.3, root
        # over ext4-iSCSI on europa's zvol).
        callisto = mkHost ./hosts/callisto/configuration.nix [ ];

        # Kamatera VPS (persistent, disk-booted; not a fleet member — built
        # standalone, not via mkHost). The raw disk image is built with nixpkgs'
        # make-disk-image.nix (see hosts/pallene/disk-configuration.nix),
        # compressed, and served for Kamatera's "Import from URL" flow.
        pallene = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [ ./hosts/pallene/disk-configuration.nix ];
        };
      };

      # Build the raw 10 GB disk image for Kamatera:
      #   nix build .#pallene-raw
      # The output is result/nixos.img — compress with `xz -T0 -9` before serving.
      packages.x86_64-linux.pallene-raw = self.nixosConfigurations.pallene.config.system.build.raw;

      # The TFTP half of the netboot chain (ipxe.efi + undionly.kpxe) — the
      # part that lives in europa's closure. Exposed standalone (built with
      # the untuned nixpkgs, see pxeModule above) so it's independently
      # checkable without pulling in europa's whole (gccarch-x86-64-v3-tuned)
      # system closure. Contains NO callisto build products since the split;
      # those are pxe-netboot-assets below.
      packages.x86_64-linux.pxe-tftproot = pxeTftpRoot;

      # The HTTP half: boot.ipxe + callisto's bzImage/initrd. Deliberately a
      # standalone package rather than part of europa's system closure, so
      # building europa never builds callisto. callisto builds and publishes it
      # to europa with
      #   systemctl start jupiter-pxe-publish.service
      # (jupiter.pxe.publish.flakeRef points at this attr). v3-tagged: only
      # substitutes/builds where gccarch-x86-64-v3 is available.
      packages.x86_64-linux.pxe-netboot-assets = pxeNetbootAssets;

      # dsh — DeepSeek Harness CLI + web UI: REMOVED 2026-10 (module
      # modules/services/dsh.nix + pkgs/dsh deleted with it).

      # suno-backfill — one-shot longitudinal re-scrape of a known id list
      # (arXiv 2509.11824 suno_urls CSV) into fleet Postgres
      # (suno.backfill_2024). Operator tool for the suno research lane; run
      # on callisto with the suno_database_url sops secret. See
      # pkgs/suno-backfill/default.nix for the full story.
      packages.x86_64-linux.suno-backfill =
        nixpkgs.legacyPackages.x86_64-linux.callPackage ./pkgs/suno-backfill
          { };

      # suno-top — credential-free public-catalogue harvester daemon
      # (trending feed + creator crawl + tag search + playlist/editorial
      # discovery; see pkgs/suno-top/main.go). Exposed so
      # `nix build .#suno-top` verifies the in-tree Go source standalone;
      # consumed by callisto via modules/services/suno-top.nix.
      packages.x86_64-linux.suno-top =
        nixpkgs.legacyPackages.x86_64-linux.callPackage ./pkgs/suno-top
          { };

      # roster-writer — the ISS/Kronos roster sole-writer (spec §8.1/§8.2):
      # n8n-parity parser (PARITY.md), fleet-Postgres custody + retained MQTT
      # contract for HA. Exposed so `nix build .#roster-writer` verifies the
      # in-tree Go source standalone; consumed by callisto via
      # modules/services/roster-writer.nix.
      packages.x86_64-linux.roster-writer =
        nixpkgs.legacyPackages.x86_64-linux.callPackage ./pkgs/roster-writer
          { };

      # meshcentral — web-based remote monitoring and management server, built
      # from the owner's fork at a pinned revision (pkgs/meshcentral). Exposed
      # standalone (untuned legacyPackages, same as dsh/ariang) so the
      # npmDepsHash can be recomputed via `nix build .#meshcentral` without
      # pulling europa's whole x86-64-v3-tuned closure. Consumed by europa via
      # modules/services/meshcentral.nix's pkgs.callPackage. nodejs_22 is
      # pinned explicitly: the fork's .npmrc sets engine-strict and upstream
      # supports Node >=20 LTS.
      packages.x86_64-linux.meshcentral = (
        import ./pkgs/meshcentral {
          lib = nixpkgs.lib;
          fetchFromGitHub = nixpkgs.legacyPackages.x86_64-linux.fetchFromGitHub;
          buildNpmPackage = nixpkgs.legacyPackages.x86_64-linux.buildNpmPackage;
          nodejs = nixpkgs.legacyPackages.x86_64-linux.nodejs_22;
        }
      );

      # suno-backup — Go daemon that mirrors a Suno account's WAV masters +
      # the complete per-clip metadata into europa's tank/archive/suno dataset.
      # Built from in-tree stdlib-only source. Exposed standalone so the
      # vendorHash can be recomputed via `nix build .#suno-backup` without
      # pulling europa's whole bdver4-tuned closure. Consumed by the host via
      # modules/services/suno-backup.nix's pkgs.callPackage.
      packages.x86_64-linux.suno-backup = (
        import ./pkgs/suno-backup {
          lib = nixpkgs.lib;
          buildGoModule = nixpkgs.legacyPackages.x86_64-linux.buildGoModule;
        }
      );

      # nom-web — browser UI for nix's internal-json build logs (see
      # pkgs/nom-web/default.nix). Exposed standalone for the same reason as
      # suno-backup above. Consumed by modules/services/nom-web.nix.
      packages.x86_64-linux.nom-web = (
        import ./pkgs/nom-web {
          lib = nixpkgs.lib;
          buildGoModule = nixpkgs.legacyPackages.x86_64-linux.buildGoModule;
        }
      );

      # suno-web — browser UI over the archive suno-backup mirrors: search,
      # metadata filtering, the clip derivation graph, playlists and playback.
      # Unlike suno-backup/nom-web above this is NOT built from in-tree source
      # — it lives in its own repository (github:belikh/suno-web) and arrives
      # as a flake input. Re-exported here so `nix build .#suno-web` still
      # works from this tree, and consumed by europa via sunoWebModule.
      packages.x86_64-linux.suno-web = suno-web.packages.x86_64-linux.suno-web;
      packages.x86_64-linux.toshiba-tcxwave-tools = toshiba-tcxwave-tools.packages.x86_64-linux.default;

      # `nix flake check` evaluates every registered host closure.
      checks.x86_64-linux =
        (builtins.mapAttrs (_: host: host.config.system.build.toplevel) self.nixosConfigurations)
        // {
          # systemd-initrd iSCSI root (modules/boot/iscsi-root.nix, used by
          # callisto): two-VM boot from an iSCSI LUN over DHCP.
          iscsi-root = untunedPkgs.testers.runNixOSTest ./tests/iscsi-root.nix;
        };

      # Documentation site: auto-generated from all jupiter.* modules
      # Uses an existing host configuration (amalthea) which already has all
      # modules properly imported and evaluated with correct defaults.
      # Exposed under packages (not a bare `docs` output, which flake check
      # flags as unknown) so `nix build .#docs` keeps working.
      packages.x86_64-linux.docs =
        let
          # Get the options from the amalthea host configuration
          # This includes all jupiter.* options plus all NixOS base options
          eval = self.nixosConfigurations.amalthea;
          optionsDoc = untunedPkgs.nixosOptionsDoc { options = eval.options; };
          allOptionsMarkdown = optionsDoc.optionsCommonMark;
          lib = untunedPkgs.lib;
          modulesDir = ./modules;
          # Get subdirectories of modules/ (these are the categories), exclude files
          categoryDirs = builtins.filter (
            d: builtins.pathExists (modulesDir + "/${d}") && !lib.strings.hasSuffix ".nix" d
          ) (builtins.attrNames (builtins.readDir modulesDir));
          # Pure derivation inputs (no `date`/`git rev-parse` in buildPhase —
          # those made the build impure and uncacheable across checkouts):
          # the commit comes from self.rev ("dirty" when the tree is dirty).
          timestamp = "";
          commit = self.rev or "dirty";
        in
        untunedPkgs.stdenv.mkDerivation {
          name = "jupiter-os-docs";
          src = ./.;
          nativeBuildInputs = [ untunedPkgs.mdbook ];
          buildPhase = ''
                      mkdir -p src

                      # book.toml
                      cat > book.toml <<'BOOK_EOF'
            [book]
            title = "Jupiter OS — Module Reference"
            description = "Auto-generated documentation for all jupiter.* NixOS modules"
            authors = ["Jupiter OS Maintainers"]
            src = "src"
            language = "en"

            [build]
            build-dir = "book"

            [output.html]
            default-theme = "light"
            preferred-dark-theme = "dark"
            curly-quotes = true
            mathjax = false
            additional-css = []
            additional-js = []
            fold = { enable = true, level = 2 }
            site-url = "https://belikh.github.io/jupiter-os/"
            git-repository-url = "https://github.com/belikh/jupiter-os/"
            edit-url-template = "https://github.com/belikh/jupiter-os/edit/main/{path}"

            [output.html.favicon]
            # Use the Fallout splash icon if available
            BOOK_EOF

                      # index.md — landing page
                      cat > src/index.md <<'INDEX_EOF'
            # Jupiter OS Module Reference

            Welcome to the auto-generated reference for all **jupiter.\*** NixOS modules in the Jupiter OS fleet.

            > **Jupiter OS** is a declarative, ZFS-backed NixOS monorepo for the Jupiter home/lab infrastructure — currently 7 registered hosts (4 TCx Wave dashboard kiosks, 1 ZFS NAS, 1 build server, 1 VPS builder), rebuilt from scratch one machine at a time.

            ---

            ## Quick Links

            - **Repository**: [github.com/belikh/jupiter-os](https://github.com/belikh/jupiter-os)
            - **Fleet Status**: See `STATUS` table in [CLAUDE.md](https://github.com/belikh/jupiter-os/blob/main/CLAUDE.md)
            - **Architecture**: [jupiterOS domain reference](references/domains/jupiterOS.md)

            ---

            ## Module Categories

            Each category below contains modules that define `jupiter.<category>.*` options. Browse the full options reference on the **Options Reference** page.

            INDEX_EOF

                      # Add category links to index.md
                      for cat in ${toString categoryDirs}; do
                        echo "- [$cat](options.html)" >> src/index.md
                      done

                      # Pure: commit comes from self.rev (evaluated, not
                      # shelled out); no timestamp — it made every build
                      # uncached and differed per rebuild of the same tree.
                      commit='${commit}'

                      cat >> src/index.md <<INDEX_EOF2

            ---

            ## Generation Info

            - **Generated from**: \`flake.nix\` \`packages.docs\`
            - **Toolchain**: \`nixosOptionsDoc\` + \`mdBook\`
            - **Commit**: $commit

            > This documentation is regenerated on every push to \`main\` via GitHub Actions.
            INDEX_EOF2

                      # SUMMARY.md - single options reference page with folded sections
                      cat > src/SUMMARY.md <<'SUMMARY_EOF'
            - [Overview](index.md)
            - [Options Reference](options.md)
            SUMMARY_EOF

                      # Copy the generated CommonMark to src/
                      cp ${allOptionsMarkdown} src/options.md

                      # Build the site
                      mdbook build
          '';
          installPhase = ''
            mkdir -p $out
            cp -r book/* $out/
          '';
        };

      # pkgs.nixfmt: nixfmt-rfc-style was merged upstream and is now an
      # alias of exactly this package (eval warns on the old name).
      formatter.x86_64-linux = nixpkgs.legacyPackages.x86_64-linux.nixfmt;

      devShells.x86_64-linux.default =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        in
        pkgs.mkShell {
          packages = with pkgs; [
            sops
            age
            ssh-to-age
            nixfmt
            # Pinned Go toolchain for the arcade-webapp L1 lane (arcade
            # remediation W0): `make check-arcade-webapp` runs go vet +
            # go test -race (and the fixture gate) with exactly this go,
            # pinned by flake.lock — identical for CI, humans and agents,
            # no registry/channel drift.
            go
          ];
        };
    };
}
