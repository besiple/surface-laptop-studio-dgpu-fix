{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.surface-laptop-studio.dgpu;
  nvidiaPkg = config.hardware.nvidia.package;

  patchNvidiaPackage =
    pkg:
    pkg
    // {
      open = pkg.open.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ../patches/nvidia-nvpcf-surface.patch ];
      });
    };

  initScript = pkgs.writeShellApplication {
    name = "surface-dgpu-init";
    runtimeInputs = [
      pkgs.kmod
      nvidiaPkg.bin
    ] ++ lib.optional cfg.vramOverclock.enable pkgs.python3;
    text = ''
      # Ensure NVIDIA driver client is alive before firing ACPI notification
      nvidia-smi -q >/dev/null 2>&1 || true

      modprobe acpi_call 2>/dev/null || true
      if [ -e /proc/acpi/call ]; then
        # Function 7 with Arg3=1 sets SACT=1, clears negative power offsets, and sends unthrottle notification 0xD1
        echo '\_SB.SGPC._DSM bbbf19da988b8b7429ced12810bfe9d90 0 7 1' > /proc/acpi/call
        # Function 3 with Arg3=0x78 sets AC cTGP power offset to +15W (120 * 125mW = +15000mW = +15W cTGP boost)
        echo '\_SB.SGPC._DSM bbbf19da988b8b7429ced12810bfe9d90 0 3 0x78' > /proc/acpi/call
        # Function 2 with Arg3=0x0320 sets SPWR to 50W (800 * 0.0625W = 50.0W) and notifies NPCF (0xC0)
        echo '\_SB.SGPC._DSM bbbf19da988b8b7429ced12810bfe9d90 0 2 0x0320' > /proc/acpi/call
        # Function 1 with Arg3=1 enables SMF Boost
        echo '\_SB.SGPC._DSM bbbf19da988b8b7429ced12810bfe9d90 0 1 1' > /proc/acpi/call
      fi
    ''
    + lib.optionalString cfg.vramOverclock.enable ''
      # Apply VRAM Memory Clock Offset via NVML (default +1300 MT/s = +650 MHz / 6.15 GHz effective)
      python3 -c '
      import ctypes
      for path in (
          "${lib.getLib nvidiaPkg}/lib/libnvidia-ml.so.1",
          "/run/opengl-driver/lib/libnvidia-ml.so.1",
          "libnvidia-ml.so.1",
      ):
          try:
              nvml = ctypes.CDLL(path)
              nvml.nvmlInit()
              h = ctypes.c_void_p()
              if nvml.nvmlDeviceGetHandleByIndex(0, ctypes.byref(h)) == 0:
                  nvml.nvmlDeviceSetMemClkVfOffset(h, ${toString cfg.vramOverclock.offset})
              nvml.nvmlShutdown()
              break
          except Exception:
              continue
      ' 2>/dev/null || true
    '';
  };
in
{
  options.hardware.surface-laptop-studio.dgpu = {
    enable = lib.mkEnableOption "Surface Laptop Studio dGPU 10W throttle fix, D3cold power management, and SGPC 50W initialization";

    configurePowerManagement = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to configure NixOS NVIDIA options for Runtime D3 (D3cold),
        Wayland sleep stability (NVreg_PreserveVideoMemoryAllocations=1),
        modesetting, and nvidia-persistenced.
      '';
    };

    nvpcfPatch = {
      enable = lib.mkEnableOption "NVIDIA open-gpu-kernel-modules NVPCF patch for full 50W Dynamic Boost";

      basePackage = lib.mkOption {
        type = lib.types.package;
        default = config.boot.kernelPackages.nvidiaPackages.latest;
        defaultText = lib.literalExpression "config.boot.kernelPackages.nvidiaPackages.latest";
        description = ''
          Base NVIDIA driver package whose open kernel modules will be patched
          with `nvidia-nvpcf-surface.patch` when `nvpcfPatch.enable` is true.
        '';
      };
    };

    vramOverclock = {
      enable = lib.mkEnableOption "+650 MHz (6.15 GHz) GDDR6 VRAM memory clock offset via NVML";

      offset = lib.mkOption {
        type = lib.types.int;
        default = 1300;
        description = ''
          Memory clock offset in MT/s passed to `nvmlDeviceSetMemClkVfOffset`.
          1300 MT/s corresponds to +650 MHz (6.15 GHz effective).
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.nvpcfPatch.enable || config.hardware.nvidia.open;
        message = "hardware.surface-laptop-studio.dgpu.nvpcfPatch.enable requires hardware.nvidia.open = true.";
      }
      {
        assertion = !cfg.nvpcfPatch.enable || (cfg.nvpcfPatch.basePackage ? open);
        message = "hardware.surface-laptop-studio.dgpu.nvpcfPatch.basePackage must provide an `.open` kernel module package.";
      }
      {
        assertion = !cfg.nvpcfPatch.enable || !config.hardware.nvidia.dynamicBoost.enable;
        message = "hardware.surface-laptop-studio.dgpu.nvpcfPatch.enable conflicts with hardware.nvidia.dynamicBoost.enable (nvidia-powerd).";
      }
    ];

    boot.extraModulePackages = [ config.boot.kernelPackages.acpi_call ];
    boot.kernelModules = [ "acpi_call" ];

    hardware.nvidia = lib.mkMerge [
      (lib.mkIf cfg.configurePowerManagement {
        nvidiaPersistenced = lib.mkDefault true;
        modesetting.enable = lib.mkDefault true;
        powerManagement.enable = lib.mkDefault true;
        powerManagement.finegrained = lib.mkDefault true;
      })
      (lib.mkIf cfg.nvpcfPatch.enable {
        open = lib.mkDefault true;
        dynamicBoost.enable = lib.mkDefault false;
        package = patchNvidiaPackage cfg.nvpcfPatch.basePackage;
      })
    ];

    environment.systemPackages = [ initScript ];

    systemd.services.surface-dgpu-init = {
      description = "Initialize Surface Graphics Power Controller (Fix 10W Bug & Unlock 50W TGP)";
      after = [
        "systemd-modules-load.service"
        "nvidia-persistenced.service"
      ];
      wants = [ "nvidia-persistenced.service" ];
      before = [
        "display-manager.service"
        "graphical.target"
      ];
      conflicts = [ "nvidia-powerd.service" ];
      wantedBy = [
        "graphical.target"
        "multi-user.target"
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe initScript;
        RemainAfterExit = true;
      };
    };

    powerManagement.resumeCommands = ''
      ${lib.getExe initScript}
    '';
  };
}
