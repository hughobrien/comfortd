{
  description = "comfortd — HomeKit bridge and web UI for Mitsubishi Comfort (Kumo Cloud) air conditioners";

  inputs = {
    ci.url = "git+https://forgejo.wg/hughobrien/ci.git?ref=main";
    nixpkgs.follows = "ci/nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      ci,
    }:
    let
      forAllSystems = nixpkgs.lib.genAttrs ci.lib.systems;

      # nixpkgs lags templ; keep this in step with the templ version in go.mod
      # (the *_templ.go files and the drift check use it). Drop when nixpkgs catches up.
      templOverlay = _final: prev: {
        templ =
          if prev.lib.versionAtLeast prev.templ.version "0.3.1118" then
            throw "nixpkgs now ships templ ${prev.templ.version}: delete templOverlay from flake.nix"
          else
            prev.templ.overrideAttrs rec {
              version = "0.3.1118";
              src = prev.fetchFromGitHub {
                owner = "a-h";
                repo = "templ";
                rev = "v${version}";
                hash = "sha256-4ARBfwLD37FSCC3pgYWomsXRThl8NkHLte8awD0/Ddo=";
              };
              vendorHash = "sha256-SI3Y7eqw+sLvBmRi7r4Oc30ovIKvFRGxdXF8fyKog9g=";
            };
      };

      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          overlays = [ templOverlay ];
        };

      version = "0.1.0";

      comfortd-pkg =
        pkgs:
        pkgs.buildGo127Module {
          pname = "comfortd";
          inherit version;
          src = ./.;
          # When go.mod/go.sum change, set this to
          # pkgs.lib.fakeHash, run the gate build, and paste the `got:` hash.
          vendorHash = "sha256-83VQsyb89ZmVV1vepC8rcoyxGRweQmPmKtXPDEedLIE=";
          subPackages = [ "cmd/comfortd" ];
          ldflags = [
            "-s"
            "-w"
            "-X main.version=${version}"
          ];
          doCheck = true;
          meta = {
            description = "HomeKit bridge and web UI for Mitsubishi Comfort air conditioners";
            license = pkgs.lib.licenses.gpl3Plus;
            platforms = pkgs.lib.platforms.unix;
            mainProgram = "comfortd";
          };
        };

      moduleSystem =
        extra:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            self.nixosModules.default
            {
              boot.isContainer = true;
              system.stateVersion = "26.05";
              networking.hostName = "my-host";
              services.comfortd = {
                enable = true;
                credentialsFile = "/run/keys/comfortd";
                prometheus.enable = true;
                push.offsite.url = "http://offsite:8428";
              };
            }
            extra
          ];
        };

      # Evaluation fails (so the check does) if the options stop doing their job.
      moduleCheck =
        let
          vm = (moduleSystem { services.victoriametrics.enable = true; }).config;
          prom =
            (moduleSystem {
              services.prometheus = {
                enable = true;
                extraFlags = [ "--web.enable-remote-write-receiver" ];
              };
            }).config;
          # The two HomeKit settings that used to do nothing must now trip an assertion.
          bad = c: (moduleSystem { services.comfortd = c; }).config.assertions;
          failing = as: lib.filter (a: !a.assertion) as;
          inherit (nixpkgs) lib;
          job = jobs: lib.findFirst (j: j.job_name == "comfortd") null jobs;
          drops =
            j:
            lib.any (
              r: r.source_labels == [ "pushed_my_host" ] && r.regex == "true" && r.action == "drop"
            ) j.metric_relabel_configs;
        in
        assert lib.hasInfix "my_host=http://127.0.0.1:8428"
          vm.systemd.services.comfortd.serviceConfig.ExecStart;
        assert lib.hasInfix "offsite=http://offsite:8428"
          vm.systemd.services.comfortd.serviceConfig.ExecStart;
        assert drops (job vm.services.victoriametrics.prometheusConfig.scrape_configs);
        assert vm.services.prometheus.scrapeConfigs == [ ];
        assert lib.hasInfix "my_host=http://127.0.0.1:9090"
          prom.systemd.services.comfortd.serviceConfig.ExecStart;
        assert drops (job prom.services.prometheus.scrapeConfigs);
        assert
          lib.length (
            failing (bad {
              homekit.enable = true;
            })
          ) == 1;
        assert
          lib.length (
            failing (bad {
              homekit = {
                enable = true;
                units = [ "office" ];
              };
              openFirewall = true;
            })
          ) == 1;
        assert
          failing (bad {
            homekit = {
              enable = true;
              units = [ "office" ];
              port = 51826;
            };
            openFirewall = true;
          }) == [ ];
        assert
          (job
            (moduleSystem {
              services.victoriametrics.enable = true;
              services.comfortd.listen = ":9879";
            }).config.services.victoriametrics.prometheusConfig.scrape_configs
          ).static_configs == [ { targets = [ "127.0.0.1:9879" ]; } ];
        assert lib.hasInfix "--hap-ifaces lan"
          (moduleSystem {
            services.comfortd.homekit = {
              enable = true;
              units = [ "office" ];
              interfaces = [ "lan" ];
            };
          }).config.systemd.services.comfortd.serviceConfig.ExecStart;
        assert vm.services.comfortd.backstop == "15m";
        vm.systemd.units."comfortd.service".unit;

      moduleCheckDir =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        in
        pkgs.runCommand "module-check" { unit = moduleCheck; } ''
          mkdir -p "$out"
          ln -s "$unit" "$out/unit"
        '';

      defaultModule =
        { pkgs, lib, ... }:
        {
          imports = [ ./nix/module.nix ];
          services.comfortd.package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        };
    in
    ci.lib.repo {
      inherit self;
      lintArgs.markdownExclude = [ "docs/superpowers" ];
      packages =
        p:
        [
          p.go_1_27
          p.gopls
          p.gotools
          (pkgsFor p.stdenv.hostPlatform.system).templ
        ]
        # clang on Darwin shadows Xcode clang; only the Linux -race check needs it.
        ++ p.lib.optionals p.stdenv.hostPlatform.isLinux [ p.clang ];
      env.GOTOOLCHAIN = "local";
      checks =
        p:
        let
          goPkg = comfortd-pkg (pkgsFor p.stdenv.hostPlatform.system);
        in
        {
          gofmt = {
            command = "drift=$(gofmt -l . | grep -v '^vendor/' || true); [ -z \"$drift\" ] || { echo \"gofmt drift: $drift\"; exit 1; }";
            quick = true;
            inBuildOf = goPkg;
          };
          vet = {
            command = "go vet ./...";
            quick = true;
            inBuildOf = goPkg;
          };
          test = {
            command = "go test ./...";
            quick = true;
            inBuildOf = goPkg;
          };
          race = {
            command = "CGO_ENABLED=1 CC=clang go test -race ./...";
            # The race detector needs clang, which is only in the devShell on Linux.
            linuxOnly = true;
            inBuildOf = goPkg;
          };
          templ-drift = {
            command = [
              ''cp -a cmd/comfortd/ui/templates "$TMPDIR/templ-before"''
              "templ generate"
              ''diff -rq "$TMPDIR/templ-before" cmd/comfortd/ui/templates || { echo "templ drift; run 'nix run .#generate'"; exit 1; }''
            ];
            inBuildOf = goPkg;
          };
          module = {
            drv = moduleCheckDir;
            # The NixOS module is evaluated for x86_64-linux only.
            linuxOnly = true;
          };
        };
      outputs = {
        nixosModules = {
          default = defaultModule;
          comfortd = defaultModule;
        };
        packages = forAllSystems (system: rec {
          default = comfortd-pkg (pkgsFor system);
          comfortd = default;
        });
        apps = forAllSystems (
          system:
          let
            pkgs = pkgsFor system;
            pkg = comfortd-pkg pkgs;
            generateApp = pkgs.writeShellApplication {
              name = "comfortd-generate";
              runtimeInputs = [ pkgs.templ ];
              text = ''
                exec templ generate "$@"
              '';
              derivationArgs.meta = {
                description = "Regenerate *_templ.go files from cmd/comfortd/ui/templates";
                mainProgram = "comfortd-generate";
              };
            };
          in
          {
            default = {
              type = "app";
              program = pkgs.lib.getExe pkg;
              inherit (pkg) meta;
            };
            generate = {
              type = "app";
              program = pkgs.lib.getExe generateApp;
              inherit (generateApp) meta;
            };
          }
        );
      };
    };
}
