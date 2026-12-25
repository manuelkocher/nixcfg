# TU ThinkBook Manuel

# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{
  config,
  pkgs,
  userLogin,
  userNameLong,
  userEmail,
  ...
}:

{
  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
    ../../modules/mixins/users.nix
    ../../modules/mixins/gaming.nix
    ../../modules/mixins/desktop.nix
    ../../modules/mixins/git.nix
    ../../modules/mixins/audio.nix
    ../../modules/mixins/openssh.nix
    ../../modules/mixins/remote-store-cache.nix
    ../../modules/mixins/librewolf.nix
    ../../modules/mixins/dropbox.nix
    ../../modules/mixins/code-jail.nix
    ../../modules/mixins/vscode.nix
  ];

  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.edk2-uefi-shell.enable = false; # enable uefi shell

  # Enable mullvad vpn with GUI
  # https://nixos.wiki/wiki/Mullvad_VPN
  services.mullvad-vpn.enable = true;
  services.mullvad-vpn.gui.enable = true;

  # Create windows entry in systemd-boot menu
  # As seen in https://wiki.nixos.org/wiki/Dual_Booting_NixOS_and_Windows#systemd-boot_2
  # Boot into edk2 uefi shell and use "map -c" to show available disks and then "<DISK>:" and "ls EFI" to show the relevant contents
  boot.loader.systemd-boot.windows = {
    "windows" =
      let
        boot-drive = "FS1"; # edk2 device handle
      in
      {
        title = "Windows 11";
        efiDeviceHandle = boot-drive;
        sortKey = "y_windows"; # sort key; show near the bottom
      };
  };

  networking.hostName = "tanuki"; # Define your hostname.

  # Add the openconnect plugin for NetworkManager
  networking.networkmanager.plugins = with pkgs; [
    networkmanager-openconnect
  ];

  # Enable networking
  networking.networkmanager.enable = true;

  environment.systemPackages = with pkgs; [
    texlive.combined.scheme-full
    wireshark
    stable.sage
    android-studio
    jadx
    file
    eclipse-mat # heap dump analysis
    android-tools # hprof-conv
    (python314.withPackages (ps: with ps; [
      pycryptodome
      pwntools
    ]))
    conda
    godot
    exiftool
    radeontop
  ];

  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      gtk3
      glib
      cairo
      pango
      gdk-pixbuf
      xorg.libX11
      android-tools
      harfbuzz
      atk
      libepoxy
      fontconfig
    ];
  };

  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  # enable vscode with harmless extensions
  # and a jailed vscode for AI extensions
  programs.vscode-custom.enable = true;
  programs.code-jail = {
    enable = true;
    sharedClaudeLogin = true;
    settings = {
      "workbench.colorTheme" = "Default High Contrast";
      "workbench.startupEditor" = "none";                            # no Welcome tab on start
      "workbench.welcomePage.walkthroughs.openOnInstall" = false;    # no extension walkthroughs
    };
  };

  # disable NCQ
  #boot.kernelParams = [ "libata.force=4:noncq" ];

  # disable DIPM (Device-Initiated Power Management) because it interferes with NCQ
  # and leads to lags
  systemd.services."sata-ata4-maxperf" = {
    description = "Disable SATA link power management on ata4 (WD Green NCQ/DIPM race)";
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      atadir=$(dirname "$(dirname "$(readlink -f /sys/class/ata_port/ata4)")")
      host=$(basename "$(echo "$atadir"/host[0-9]*)")
      echo max_performance > "/sys/class/scsi_host/$host/link_power_management_policy"
    '';
  };

  # enable swap to counter microstutter when steam does shader pre-caching
  zramSwap = {
    enable = true;
    memoryPercent = 50;   # up to ~16G of compressed swap carved from RAM
  };
}
