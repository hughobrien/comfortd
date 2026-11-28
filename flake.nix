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
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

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

      perSystem = forAllSystems (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ templOverlay ];
          };
          ciLib = ci.lib.forSystem system;
          version = "0.1.0";

          comfortd-pkg = pkgs.buildGo127Module {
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

          lint = ciLib.lint {
            inherit self;
            markdownExclude = [ "docs/superpowers" ];
          };

          goCheck = comfortd-pkg.overrideAttrs (old: {
            pname = "comfortd-ci-gate";
            nativeBuildInputs =
              (old.nativeBuildInputs or [ ])
              ++ [ pkgs.templ ]
              ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.clang ];
            doCheck = true;
            checkPhase = ''
              runHook preCheck
              export HOME="$TMPDIR"
              go vet ./...
              drift=$(gofmt -l . | grep -v '^vendor/' || true)
              [ -z "$drift" ] || { echo "gofmt drift: $drift"; exit 1; }
              go test ./...
            ''
            + pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
              CGO_ENABLED=1 CC=clang go test -race ./...
            ''
            + ''
              cp -a cmd/comfortd/ui/templates "$TMPDIR/templ-before"
              templ generate
              diff -rq "$TMPDIR/templ-before" cmd/comfortd/ui/templates || { echo "templ drift; run 'nix run .#generate'"; exit 1; }
              runHook postCheck
            '';
          });
        in
        {
          packages = {
            default = comfortd-pkg;
            comfortd = comfortd-pkg;
          };

          apps = {
            default = {
              type = "app";
              program = pkgs.lib.getExe comfortd-pkg;
              inherit (comfortd-pkg) meta;
            };
            generate = {
              type = "app";
              program = pkgs.lib.getExe generateApp;
              inherit (generateApp) meta;
            };
          };

          devShells.default = pkgs.mkShell {
            packages =
              (with pkgs; [
                go_1_27
                gopls
                gotools
                templ
              ])
              ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.clang ]
              ++ ciLib.devShellPackages;
            env = ciLib.devShellEnv // {
              GOTOOLCHAIN = "local";
            };
          };

          checks.gate = pkgs.symlinkJoin {
            name = "gate";
            paths = [
              lint
              goCheck
            ]
            ++ pkgs.lib.optionals (system == "x86_64-linux") [ moduleCheckDir ];
          };

          formatter = pkgs.nixfmt;
        }
      );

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
    {
      nixosModules.default = defaultModule;
      nixosModules.comfortd = defaultModule;

      packages = forAllSystems (system: perSystem.${system}.packages);
      apps = forAllSystems (system: perSystem.${system}.apps);
      checks = forAllSystems (system: perSystem.${system}.checks);
      devShells = forAllSystems (system: perSystem.${system}.devShells);
      formatter = forAllSystems (system: perSystem.${system}.formatter);
    };
}
