{
  description = "Surface Laptop Studio dGPU 10W Throttle Fix, D3cold & 50W Power Uncapper";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };
    in
    {
      nixosModules = {
        default = self.nixosModules.surface-laptop-studio-dgpu-fix;
        surface-laptop-studio-dgpu-fix = import ./nix/module.nix;
      };

      lib.patchNvidiaPackage =
        pkg:
        pkg
        // {
          open = pkg.open.overrideAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./patches/nvidia-nvpcf-surface.patch ];
          });
        };

      checks.${system}.nixos-eval =
        let
          eval = nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.default
              {
                nixpkgs.config.allowUnfree = true;
                boot.loader.grub.enable = false;
                fileSystems."/" = {
                  device = "none";
                  fsType = "tmpfs";
                };
                system.stateVersion = "25.05";

                services.xserver.videoDrivers = [ "nvidia" ];
                hardware.nvidia.prime = {
                  offload.enable = true;
                  intelBusId = "PCI:0:2:0";
                  nvidiaBusId = "PCI:243:0:0";
                };

                hardware.surface-laptop-studio.dgpu = {
                  enable = true;
                  nvpcfPatch.enable = true;
                  vramOverclock.enable = true;
                };
              }
            ];
          };
          failedAssertions = map (a: a.message) (builtins.filter (a: !a.assertion) eval.config.assertions);
          execStart = builtins.unsafeDiscardStringContext eval.config.systemd.services.surface-dgpu-init.serviceConfig.ExecStart;
        in
        assert failedAssertions == [ ];
        assert builtins.elem "acpi_call" eval.config.boot.kernelModules;
        assert eval.config.hardware.nvidia.open;
        pkgs.runCommand "nixos-eval-check" { } ''
          test -n "${execStart}"
          touch $out
        '';
    };
}
