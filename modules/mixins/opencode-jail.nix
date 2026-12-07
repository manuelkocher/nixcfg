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
  opencodeBin = lib.getExe opencode;

  q = lib.escapeShellArg;

  extraBindArgs = lib.concatStringsSep "\n" (
    map (p: "args+=(--bind-try ${q p} ${q p})") cfg.extraBinds
    ++ map (p: "args+=(--ro-bind-try ${q p} ${q p})") cfg.extraReadOnlyBinds
  );

  settingsFile = pkgs.writeText "opencode-jail-settings.json" (builtins.toJSON cfg.settings);

  opencode-jail = pkgs.writeShellApplication {
    name = "opencode-jail";
    runtimeInputs = [ pkgs.bubblewrap pkgs.coreutils pkgs.kdePackages.kdialog pkgs.findutils ];
    text = ''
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
        /|/nix|/nix/*|/etc|/etc/*|/run|/run/*|/proc|/proc/*|/dev|/dev/*|/sys|/sys/*|/tmp)
          die "Refusing to open $proj: too broad for a jail." ;;
      esac
      # Refuse $HOME itself and anything above it
      home=$(realpath -- "$HOME")
      case "$home/" in
        "$proj"/*) die "Refusing to open $proj: it contains your home directory." ;;
      esac
      # Refuse folders that hold private data (keys, tokens, app state, the jails)
      base="''${XDG_DATA_HOME:-$HOME/.local/share}/opencode-jail"
      for d in "$home/.ssh" "$home/.gnupg" "$home/.password-store" "$home/.config" \
               "$home/.local" "$home/.cache" "$home/.mozilla" "$home/.pki" \
               "$home/.aws" "$home/.kube" "$home/.docker" "$base"; do
        d=$(realpath -m -- "$d")
        case "$proj/" in
          "$d"/*) die "Refusing to open $proj: it is inside $d, which holds private data." ;;
        esac
      done

      # ── Per-project private state ──────────────────────────────────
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

      # ── Build args array ─────────────────────────────────────────────
      # No --new-session: OpenCode stays in the terminal's foreground process
      # group, so Ctrl+C, Ctrl+Z and window resizes reach it. Terminal input
      # injection (TIOCSTI) is blocked by the dev.tty.legacy_tiocsti sysctl.
      # --die-with-parent: if this launcher is killed (e.g. the terminal is
      # closed), the jail goes with it. When OpenCode exits, the jail's PID
      # namespace ends and leftover processes (LSPs, shells) are killed.
      args=(
        --die-with-parent
        --unshare-user --disable-userns
        --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try
        --cap-drop ALL
        --clearenv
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
        --proc /proc --dev /dev
        --tmpfs /tmp
        --tmpfs /home
        --bind "$jail/home" "$HOME"
        --bind "$jail/run" "$rt"
        --setenv HOME "$HOME"
        --setenv XDG_RUNTIME_DIR "$rt"
      )

      # ── Environment: only allowlisted variables enter the jail ─────
      # Everything else (direnv-loaded .env values, exported tokens,
      # DISPLAY/WAYLAND_DISPLAY, agent sockets) is dropped by --clearenv.
      for v in PATH TERM COLORTERM TERM_PROGRAM TERMINFO TERMINFO_DIRS NO_COLOR \
               LANG LANGUAGE LC_ALL LC_CTYPE LC_MESSAGES LOCALE_ARCHIVE TZ TZDIR \
               USER LOGNAME SHELL EDITOR VISUAL ${lib.escapeShellArgs cfg.passEnv}; do
        if [ -n "''${!v+x}" ]; then args+=(--setenv "$v" "''${!v}"); fi
      done

      # ── Project directory ──────────────────────────────────────────
      args+=(--bind "$proj" "$proj" --chdir "$proj")

      ${lib.optionalString cfg.hideDotEnv ''
        # Mask every .env* file (at any depth) with an empty read-only file.
        # Only covers .env* files that exist at launch.
        while IFS= read -r -d "" f; do
          args+=(--ro-bind /dev/null "$f")
        done < <(find "$proj" -name .git -prune -o -type f -name '.env*' -print0)
      ''}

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

      # OpenCode is a terminal app: no Wayland/X11 socket or GPU is passed in,
      # and DISPLAY/WAYLAND_DISPLAY are not in the environment allowlist.
      exec bwrap "''${args[@]}" -- ${opencodeBin} "$proj"
    '';
  };

  desktopItem = pkgs.makeDesktopItem {
    name = "opencode-jail";
    desktopName = "OpenCode (jailed)";
    genericName = "AI Code Editor, one project per sandbox";
    exec = "opencode-jail %f";
    terminal = true;
    icon = "utilities-terminal";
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

    hideDotEnv = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Hide .env* files (.env, .env.dev, .env.local, ...) anywhere in the
        project by mounting an empty read-only file over each one. The rest
        of the project is mounted read-write as usual. Only .env* files that
        exist when the jail starts are hidden.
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

    passEnv = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "ANTHROPIC_API_KEY" ];
      description = ''
        Names of extra environment variables passed into the jail. Everything
        not on the built-in allowlist (PATH, TERM, LANG, ...) or in this list
        is dropped, including values direnv loaded from .env files.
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
    } {
      assertion = lib.all (n: builtins.match "[A-Za-z_][A-Za-z0-9_]*" n != null) cfg.passEnv;
      message = "programs.opencode-jail.passEnv must contain environment variable names only.";
    }];

    # Without --new-session, the jail shares the terminal; this keeps it from
    # pushing keystrokes into your shell after it exits (TIOCSTI).
    boot.kernel.sysctl."dev.tty.legacy_tiocsti" = 0;

    # Only the jailed launcher is installed, never a plain `opencode`
    environment.systemPackages = [ opencode-jail ] ++ lib.optional cfg.desktopEntry desktopItem;
  };
}
