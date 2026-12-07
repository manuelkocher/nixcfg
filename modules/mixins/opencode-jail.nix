# opencode-jail.nix — OpenCode in a per-project bubblewrap jail.
#
# Usage in configuration.nix:
#   imports = [ ./opencode-jail.nix ];
#   programs.opencode-jail.enable = true;
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.opencode-jail;
  inherit (lib) mkOption types;

  # Get the opencode package
  opencode = if cfg.package != null then cfg.package else pkgs.opencode;

  q = lib.escapeShellArg;

  extraBindArgs = lib.concatStringsSep "\n" (
    map (p: "args+=(--bind-try ${q p} ${q p})") cfg.extraBinds
    ++ map (p: "args+=(--ro-bind-try ${q p} ${q p})") cfg.extraReadOnlyBinds
  );

  settingsFile = pkgs.writeText "opencode-jail-settings.json" (builtins.toJSON cfg.settings);

  # First process inside the jail. Starts OpenCode, then stays alive until
  # every OpenCode process in the jail has exited, so the jail lives exactly
  # as long as OpenCode does (however many sessions you open or close).
  jailInit = pkgs.writeShellScript "opencode-jail-init" ''
    "$@"
    while :; do
      alive=
      for d in /proc/[0-9]*; do
        p=''${d#/proc/}
        if [ "$p" != 1 ] && [ "$p" != $$ ]; then alive=1; break; fi
      done
      [ -n "$alive" ] || exit 0
      ${pkgs.coreutils}/bin/sleep 5
    done
  '';

  opencode-jail = pkgs.writeShellApplication {
    name = "opencode-jail";
    runtimeInputs = [ pkgs.bubblewrap pkgs.coreutils pkgs.kdePackages.kdialog ];
    text = ''
      opencodeBin=${lib.getExe opencode}

      die() {
        if [ -t 2 ]; then echo "opencode-jail: $1" >&2; else kdialog --error "$1"; fi
        exit 1
      }

      # ── Pick the project ───────────────────────────────────────────
      if [ $# -gt 0 ]; then
        proj=$(realpath -- "$1")
      else
        # Started from the menu/KRunner: ask, never default to $PWD (= $HOME)
        proj=$(kdialog --title "Open project in jailed OpenCode" \
                       --getexistingdirectory "$HOME") || exit 0
        proj=$(realpath -- "$proj")
      fi

      [ -d "$proj" ] || die "Not a folder: $proj"
      case "$proj" in
        /|/nix|/nix/*|/etc|/etc/*|/run|/run/*|/proc|/proc/*|/dev|/dev/*|/tmp)
          die "Refusing to open $proj: too broad for a jail." ;;
      esac
      # Refuse $HOME itself and anything above it
      case "$HOME/" in
        "$proj"/*) die "Refusing to open $proj: it contains your home directory." ;;
      esac

      # ── Per-project private state ──────────────────────────────────
      base="''${XDG_DATA_HOME:-$HOME/.local/share}/opencode-jail"
      key=$(printf %s "$proj" | sha256sum | cut -c1-16)
      jail="$base/$key"
      mkdir -p "$jail/home" "$jail/run"
      chmod 700 "$base" "$jail/run"
      printf '%s\n' "$proj" > "$jail/project"   # which jail belongs to which folder
      rt="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

      ${lib.optionalString (cfg.settings != { }) ''
        # Seed OpenCode settings into new jails; existing jails keep their edits
        mkdir -p "$jail/home/.config/opencode"
        if [ ! -e "$jail/home/.config/opencode/opencode.json" ]; then
          install -m 600 ${settingsFile} "$jail/home/.config/opencode/opencode.json"
        fi
      ''}

      # ── The jail ───────────────────────────────────────────────────
      args=(
        --new-session
        --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try
        --cap-drop ALL
        ${if cfg.allowNixDaemon then ''
          --ro-bind /nix /nix
        '' else ''
          --ro-bind /nix/store /nix/store
        ''}
        --ro-bind /etc /etc
        --symlink ${q config.environment.binsh} /bin/sh
        ${lib.optionalString (config.environment.usrbinenv != null)
          "--symlink ${q config.environment.usrbinenv} /usr/bin/env"}
        --ro-bind /run/current-system /run/current-system
        --ro-bind-try /run/opengl-driver /run/opengl-driver
        --ro-bind-try /run/systemd/resolve /run/systemd/resolve
        --ro-bind-try /run/nscd /run/nscd
        --proc /proc --dev /dev --dev-bind-try /dev/dri /dev/dri
        --tmpfs /tmp
        --tmpfs /home
        --bind "$jail/home" "$HOME"
        --bind "$jail/run" "$rt"
        --bind "$proj" "$proj"
        --setenv HOME "$HOME"
        --setenv XDG_RUNTIME_DIR "$rt"
        --unsetenv DBUS_SESSION_BUS_ADDRESS
        --unsetenv SSH_AUTH_SOCK
        --chdir "$proj"
      )

      ${lib.optionalString cfg.sharedOpencodeConfig ''
        # One OpenCode config for all jails (projects can see each other's
        # OpenCode config, but still not each other's files)
        mkdir -p "$base/shared-opencode"
        args+=(--bind "$base/shared-opencode" "$HOME/.opencode-shared"
               --setenv OPENCODE_CONFIG_DIR "$HOME/.opencode-shared")
      ''}

      ${lib.optionalString cfg.readOnlyGit ''
        # Keep the repo's .git read-only inside the jail, so nothing in the
        # jail can plant hooks or config that would run the next time git
        # touches this repo on the host. Commit from the host. Only covers
        # a .git that exists at launch.
        if [ -d "$proj/.git" ]; then
          gitdir=$(realpath -- "$proj/.git")   # also covers a symlinked .git
          case "$gitdir" in
            "$proj"/*) args+=(--ro-bind "$gitdir" "$gitdir") ;;
          esac
        fi
      ''}

      ${extraBindArgs}

      flags=()

      if [ -n "''${WAYLAND_DISPLAY:-}" ] && [ -S "$rt/$WAYLAND_DISPLAY" ]; then
        args+=(--ro-bind "$rt/$WAYLAND_DISPLAY" "$rt/$WAYLAND_DISPLAY")
        flags+=(--ozone-platform=wayland)
      else
        ${if cfg.allowX11 then ''
          # X11 fallback: works, but X11 does not isolate windows from each other
          args+=(--ro-bind /tmp/.X11-unix /tmp/.X11-unix)
          if [ -n "''${XAUTHORITY:-}" ]; then
            args+=(--ro-bind "$XAUTHORITY" "$XAUTHORITY")
          fi
        '' else ''
          die "No Wayland display found. Refusing to fall back to X11, which would let the jail read and type into your other windows. (Set programs.opencode-jail.allowX11 to allow it.)"
        ''}
      fi

      # If this project's OpenCode is already running, `opencode` hands the folder
      # to it (via the socket in the jail's runtime dir) and this jail exits.
      exec bwrap "''${args[@]}" -- ${jailInit} ${opencodeBin} "''${flags[@]}" "$proj"
    '';
  };

  desktopItem = pkgs.makeDesktopItem {
    name = "opencode-jail";
    desktopName = "OpenCode (jailed)";
    genericName = "AI Code Editor, one project per sandbox";
    exec = "opencode-jail %f";
    icon = "${opencode}/share/pixmaps/opencode.png";
    categories = [ "Development" "IDE" ];
    mimeTypes = [ "inode/directory" ];
  };
in
{
  options.programs.opencode-jail = {
    enable = lib.mkEnableOption "OpenCode in a per-project bubblewrap jail";

    package = lib.mkPackageOption pkgs "opencode" { };

    settings = mkOption {
      type = types.attrsOf types.anything;
      default = { };
      example = { "model" = "claude-sonnet-4-6"; "autoshare" = false; };
      description = "OpenCode user settings seeded into each new jail. Existing jails keep their own edits.";
    };

    sharedOpencodeConfig = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Share one OpenCode config dir across all jails,
        so you log in once. Projects still can't see each other's files.
      '';
    };

    extraBinds = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Absolute paths mounted read-write into every jail.";
    };

    extraReadOnlyBinds = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Absolute paths mounted read-only into every jail.";
    };

    readOnlyGit = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Mount the project's .git read-only inside the jail, so the jail can't
        plant git hooks or config that would run on the host. You can still
        read history, diff and blame in the jail, but you commit from the host.
      '';
    };

    allowNixDaemon = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Mount all of /nix, including the nix-daemon socket, so `nix develop`,
        `nix-shell` and `nix build` work inside the jail. If your user is in
        nix.settings.trusted-users, this lets the jail act as root via the
        daemon. Off by default: only /nix/store is mounted.
      '';
    };

    allowX11 = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Fall back to X11 when no Wayland display is found. X11 does not isolate
        windows, so the jail could read keystrokes from and type into other
        windows. Off by default: opencode-jail refuses to start instead.
      '';
    };

    desktopEntry = mkOption {
      type = types.bool;
      default = true;
      description = "Add a \"OpenCode (jailed)\" entry to the application menu and Dolphin's Open With.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = lib.all (lib.hasPrefix "/") (cfg.extraBinds ++ cfg.extraReadOnlyBinds);
      message = "programs.opencode-jail.extraBinds / extraReadOnlyBinds must be absolute paths.";
    }];

    # Only the jailed launcher is installed, never a plain `opencode`
    environment.systemPackages = [ opencode-jail ] ++ lib.optional cfg.desktopEntry desktopItem;
  };
}
