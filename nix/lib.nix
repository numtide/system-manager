{
  nixpkgs ? <nixpkgs>,
  lib ? import "${nixpkgs}/lib",
  nixos ? "${nixpkgs}/nixos",
  userborn,
}:
let
  # The nixpkgs releases this branch of system-manager is developed against.
  supportedReleases = [ "27.05" ];

  checkNixpkgsRelease =
    allowUnsupportedNixpkgs: value:
    if allowUnsupportedNixpkgs || lib.elem lib.trivial.release supportedReleases then
      value
    else
      throw ''
        This version of system-manager is meant to be used with nixpkgs ${lib.concatStringsSep " or " supportedReleases}, but you are using nixpkgs ${lib.trivial.release}.

        To use System Manager main, set your nixpkgs input to nixos-unstable
        and refresh its lock with `nix flake update nixpkgs`.

        To stay on stable Nixpkgs, use a matching pair from the README
        compatibility table. For example, for 26.11:

          inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
          inputs.system-manager.url = "github:numtide/system-manager/release-26.11";
          inputs.system-manager.inputs.nixpkgs.follows = "nixpkgs";

        Set `allowUnsupportedNixpkgs = true;` in `makeSystemConfig` to bypass this check.
      '';

  self = {
    # Function that can be used when defining inline modules to get better location
    # reporting in module-system errors.
    # Usage example:
    #   { _file = "${printAttrPos (builtins.unsafeGetAttrPos "a" { a = null; })}: inline module"; }
    printAttrPos =
      {
        file,
        line,
        column,
      }:
      "${file}:${toString line}:${toString column}";

    makeSystemConfig =
      {
        modules,
        overlays ? [ ],
        extraSpecialArgs ? { },
        specialArgs ? { },
        allowUnsupportedNixpkgs ? false,
      }:
      let
        # Module that sets additional module arguments
        extraArgsModule =
          {
            lib,
            config,
            pkgs,
            ...
          }:
          {
            _file = "${self.printAttrPos (builtins.unsafeGetAttrPos "a" { a = null; })}: inline module";
            _module.args = {
              pkgs =
                let
                  cfg = config.nixpkgs;
                  systemArgs =
                    if cfg.buildPlatform != cfg.hostPlatform then
                      {
                        localSystem = cfg.buildPlatform;
                        crossSystem = cfg.hostPlatform;
                      }
                    else
                      {
                        system = cfg.hostPlatform;
                      };
                in
                import nixpkgs (
                  {
                    overlays = overlays ++ cfg.overlays;
                    inherit (config.nixpkgs) config;
                  }
                  // systemArgs
                );
              utils =
                let
                  nixosUtils = import "${nixos}/lib/utils.nix" {
                    inherit lib config pkgs;
                  };
                in
                nixosUtils
                // {
                  # Override toShellPath to use system-manager's path instead of NixOS's
                  toShellPath =
                    shell:
                    if lib.types.shellPackage.check shell then
                      "/run/system-manager/sw${shell.shellPath}"
                    else if lib.types.package.check shell then
                      throw "${shell} is not a shell package"
                    else
                      shell;
                };
              # Pass the wrapped system-manager binary down
              # TODO: Use nixpkgs version by default.
              system-manager = pkgs.callPackage ./packages/wrapper.nix {
                system-manager-unwrapped = pkgs.callPackage ../package.nix { };
              };
              userborn = userborn.packages.${config.nixpkgs.hostPlatform}.default;
            };
          };

        eval = lib.evalModules {
          specialArgs = {
            nixosModulesPath = "${nixos}/modules";
          }
          // specialArgs
          // extraSpecialArgs;
          modules = [
            extraArgsModule
            ./modules
            {
              _file = "${self.printAttrPos (builtins.unsafeGetAttrPos "a" { a = null; })}: inline module";
              build = { inherit toplevel; };
            }
            {
              _file = "${self.printAttrPos (builtins.unsafeGetAttrPos "a" { a = null; })}: inline module";
              # Pin the nixpkgs used to build this configuration, like
              # nixpkgs.lib.nixosSystem does: misc/nixpkgs-flake.nix turns this
              # into a flake registry entry and NIX_PATH=nixpkgs=flake:nixpkgs.
              config.nixpkgs.flake.source = lib.mkDefault (toString nixpkgs);
            }
            {
              config = {
                assertions = [
                  {
                    assertion = !((extraSpecialArgs != { }) && (specialArgs != { }));
                    message = "extraSpecialArgs cannot be used together with specialArgs, please use specialArgs only instead";
                  }
                ];
                warnings =
                  lib.optional (extraSpecialArgs != { })
                    "extraSpecialArgs is deprecated and will be removed in the next release, please use specialArgs instead";
              };
            }
          ]
          ++ modules;
        };

        inherit (eval) config options;
        inherit (config.nixpkgs) pkgs;

        # Build system-manager package for use in toplevel
        system-manager = pkgs.callPackage ./packages/wrapper.nix {
          system-manager-unwrapped = pkgs.callPackage ../package.nix { };
        };

        returnIfNoAssertions =
          drv:
          let
            failedAssertions = map (x: x.message) (lib.filter (x: !x.assertion) config.assertions);
          in
          if failedAssertions != [ ] then
            throw "\nFailed assertions:\n${lib.concatStringsSep "\n" (map (x: "- ${x}") failedAssertions)}"
          else
            lib.showWarnings config.warnings drv;

        servicesPath = pkgs.writeTextFile {
          name = "services";
          destination = "/services.json";
          text = lib.generators.toJSON { } config.build.services;
        };

        etcPath = pkgs.writeTextFile {
          name = "etcFiles";
          destination = "/etcFiles.json";
          text = lib.generators.toJSON { } { inherit (config.build.etc) entries staticEnv; };
        };

        linkFarmNestedEntryFromDrv = dirs: drv: {
          name = lib.concatStringsSep "/" (dirs ++ [ "${drv.name}" ]);
          path = drv;
        };
        linkFarmEntryFromDrv = linkFarmNestedEntryFromDrv [ ];
        linkFarmBinEntryFromDrv = linkFarmNestedEntryFromDrv [ "bin" ];

        toplevel =
          let
            scripts = lib.mapAttrsToList (_: script: linkFarmBinEntryFromDrv script) config.build.scripts;

            # Include the engine binary directly in the profile's bin directory.
            # The system-manager CLI wrapper invokes this engine with optional sudo.
            engineEntry = {
              name = "bin/system-manager-engine";
              path = "${system-manager}/bin/system-manager-engine";
            };

            checks = lib.imap0 (i: check: {
              name = "checks/${toString i}-${check.name}";
              path = check;
            }) config.system.checks;

            entries = [
              (linkFarmEntryFromDrv servicesPath)
              (linkFarmEntryFromDrv etcPath)
              engineEntry
            ]
            ++ scripts
            ++ checks;

            addPassthru =
              drv:
              drv.overrideAttrs (prevAttrs: {
                passthru = (prevAttrs.passthru or { }) // {
                  inherit config options;
                };
              });
          in
          addPassthru (pkgs.linkFarm "system-manager" entries);
      in
      checkNixpkgsRelease allowUnsupportedNixpkgs (returnIfNoAssertions toplevel);

    mkTestPreamble =
      {
        node,
        profile,
        action,
        arguments ? [ ],
      }:
      let
        command = lib.escapeShellArgs ([ "${profile}/bin/${action}" ] ++ arguments);
      in
      ''
        ${node}.succeed("RUST_LOG=debug ${command} 2>&1 | tee /tmp/output.log")
        ${node}.succeed("! grep -F 'ERROR' /tmp/output.log")
      '';

    activateProfileSnippet =
      {
        node,
        profile,
        timeout ? 30,
      }:
      self.mkTestPreamble {
        inherit node profile;
        action = "activate";
        arguments = lib.optionals (timeout != 30) [
          "--timeout"
          (if timeout == null then "0" else toString timeout)
        ];
      };
    deactivateProfileSnippet =
      { node, profile }:
      self.mkTestPreamble {
        inherit node profile;
        action = "deactivate";
      };
    prepopulateProfileSnippet =
      { node, profile }:
      self.mkTestPreamble {
        inherit node profile;
        action = "prepopulate";
      };
  };
in
self
