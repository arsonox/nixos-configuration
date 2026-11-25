# Discord confined with bubblewrap + a filtered D-Bus proxy.
#
# nixpkgs ships Discord as a buildFHSEnv, whose bwrap only provides an FHS
# layout: it binds every top-level directory (incl. /home and /run) and the
# full session bus. We append our own bwrap args after those auto-mounts so
# they shadow them. The args are read at runtime from fd 9 (`--args 9`), which
# only the launcher below provides, so running the inner package directly
# fails closed instead of starting unconfined.
{
  lib,
  discord,
  xdg-dbus-proxy,
  glib,
  coreutils,
  writeShellScript,
  runCommand,
}:
let
  discordBwrap = discord.overrideAttrs (old: {
    extraBwrapArgs = (old.extraBwrapArgs or [ ]) ++ [ "--args 9" ];
  });

  # Hand URLs to the desktop portal so links open in the host browser
  # instead of a browser launched inside this sandbox.
  xdgOpenShim = writeShellScript "xdg-open" ''
    exec ${glib.bin}/bin/gdbus call --session \
      --dest org.freedesktop.portal.Desktop \
      --object-path /org/freedesktop/portal/desktop \
      --method org.freedesktop.portal.OpenURI.OpenURI \
      "" "$1" {} >/dev/null
  '';
  shimDir = runCommand "discord-sandbox-shims" { } ''
    mkdir -p $out/bin
    ln -s ${xdgOpenShim} $out/bin/xdg-open
  '';

  launcher = writeShellScript "discord-sandboxed" ''
    set -euo pipefail
    PATH=${coreutils}/bin:$PATH

    rt="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    state="$rt/discord-sandbox"
    mkdir -p -m 0700 "$state/tmp"
    mkdir -p "$HOME/.config/discord"

    # Filtered session bus, one proxy per launch.
    inst=$(mktemp -d "$state/proxy.XXXXXX")
    ${xdg-dbus-proxy}/bin/xdg-dbus-proxy "$DBUS_SESSION_BUS_ADDRESS" "$inst/bus" --filter \
      --talk=org.freedesktop.Notifications \
      --talk=org.freedesktop.portal.Desktop \
      --talk=org.freedesktop.portal.Documents \
      --talk=org.freedesktop.ScreenSaver \
      --talk=org.kde.StatusNotifierWatcher \
      --own=org.mpris.MediaPlayer2.chromium.* &
    proxy_pid=$!
    trap 'kill "$proxy_pid" 2>/dev/null || true; rm -rf "$inst"' EXIT
    for _ in $(seq 100); do
      if [[ -S "$inst/bus" ]]; then break; fi
      sleep 0.05
    done
    if [[ ! -S "$inst/bus" ]]; then
      echo "discord-sandboxed: D-Bus proxy did not start" >&2
      exit 1
    fi

    args=(
      --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try
      --new-session

      # Minimal /dev plus GPU, audio and camera/capture devices.
      --dev /dev
      --tmpfs /dev/shm
    )
    for d in /dev/dri /dev/snd /dev/v4l /dev/video* /dev/media* /dev/v4l-subdev* /dev/nvidia*; do
      if [[ -e "$d" ]]; then args+=(--dev-bind "$d" "$d"); fi
    done

    args+=(
      # No system bus.
      --tmpfs /run/dbus

      # Private /tmp, shared between Discord launches (single-instance socket).
      --bind "$state/tmp" /tmp
      --tmpfs /tmp/.X11-unix
    )
    if [[ "''${DISPLAY:-}" == *:* ]]; then
      n=''${DISPLAY#*:}; n=''${n%%.*}
      args+=(--ro-bind-try "/tmp/.X11-unix/X$n" "/tmp/.X11-unix/X$n")
    fi

    # Runtime dir: only display, audio, the proxied bus and the document portal.
    args+=(
      --perms 0700 --tmpfs "$rt"
      --bind "$inst/bus" "$rt/bus"
      --ro-bind-try "$rt/pipewire-0" "$rt/pipewire-0"
      --ro-bind-try "$rt/pulse/native" "$rt/pulse/native"
      --bind-try "$rt/doc" "$rt/doc"
    )
    # Text-to-speech: without the daemon socket, libspeechd tries to spawn
    # speech-dispatcher itself, which Chromium aborts with SIGTRAP.
    if [[ -S "$rt/speech-dispatcher/speechd.sock" ]]; then
      args+=(--ro-bind "$rt/speech-dispatcher/speechd.sock" "$rt/speech-dispatcher/speechd.sock")
    else
      export NIXOS_SPEECH=False
    fi
    if [[ -n "''${WAYLAND_DISPLAY:-}" ]]; then
      w="$WAYLAND_DISPLAY"; [[ "$w" == /* ]] || w="$rt/$w"
      args+=(--ro-bind-try "$w" "$w")
    fi
    if [[ -n "''${XAUTHORITY:-}" ]]; then
      args+=(--ro-bind-try "$XAUTHORITY" "$XAUTHORITY")
    fi

    # Home: empty, except Discord's data, Downloads/Pictures and theming.
    args+=(
      --perms 0700 --tmpfs "$HOME"
      --bind "$HOME/.config/discord" "$HOME/.config/discord"
      --bind-try "$HOME/Downloads" "$HOME/Downloads"
      --bind-try "$HOME/Pictures" "$HOME/Pictures"
    )
    for p in .config/fontconfig .local/share/fonts .fonts .icons .local/share/icons \
             .config/gtk-3.0 .config/gtk-4.0 .gtkrc-2.0 .config/kdeglobals .XCompose; do
      args+=(--ro-bind-try "$HOME/$p" "$HOME/$p")
    done

    export DBUS_SESSION_BUS_ADDRESS="unix:path=$rt/bus"
    export PATH="${shimDir}/bin:$PATH"
    unset SSH_AUTH_SOCK GPG_AGENT_INFO
    cd "$HOME" # the FHS bwrap does --chdir "$PWD", which may be hidden

    ${discordBwrap}/bin/Discord "$@" 9< <(printf '%s\0' "''${args[@]}")
  '';
in
runCommand "discord-sandboxed-${discord.version}"
  {
    inherit (discord) meta;
    passthru = { inherit discordBwrap launcher; };
  }
  ''
    # Fail the build if nixpkgs ever moves extraBwrapArgs before the
    # auto-mounts: our overrides would then be shadowed and Discord would
    # silently run unconfined.
    script=$(readlink -f ${discordBwrap}/bin/Discord)
    auto=$(grep -n 'auto_mounts\[@\]}"$' "$script" | tail -1 | cut -d: -f1)
    ours=$(grep -n -- '--args 9$' "$script" | cut -d: -f1)
    if [[ -z "$auto" || -z "$ours" || "$ours" -le "$auto" ]]; then
      echo "discord-sandboxed: bwrap arg ordering changed in nixpkgs ($script)" >&2
      exit 1
    fi

    mkdir -p $out/bin $out/share/applications
    ln -s ${launcher} $out/bin/discord
    ln -s ${launcher} $out/bin/Discord
    ln -s ${discord}/share/icons $out/share/icons
    sed "s|^Exec=.*|Exec=$out/bin/discord %U|" \
      ${discord}/share/applications/discord.desktop > $out/share/applications/discord.desktop
  ''
