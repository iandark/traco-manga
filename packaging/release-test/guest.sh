#!/bin/sh
# Runs as root inside a disposable container, or a virtual machine for Snap;
# release_test.py starts it.
# Usage: guest.sh test|lint FORMAT ARTIFACT
#
# Writes one line per check to /out/results.tsv: name, status, milliseconds and
# message. Configuration arrives in RT_* environment variables.
# shellcheck disable=SC2015,SC2329 # "a && b || fail" is intended; check() calls the functions
set -u

mode="$1"
format="$2"
artifact="$3"

out=/out
work=/work
user=tester
home="/home/$user"
runtime_dir="/run/$user"
[ "$format" != snap ] || runtime_dir=/run/user/1000   # the one of the user's systemd
extracted="$work/squashfs-root"
# The comics to open. A Snap does not see /work, only the user's folders.
files="$work"
[ "$format" != snap ] || files="$home/Comics"
screen_w=1400
screen_h=900
framebuffer="$work/fb/Xvfb_screen0"
export LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive

# shellcheck source=packaging/cache/guest.sh
. /cache.sh

mkdir -p "$out" "$work/fb"
chmod 755 "$work"
: > "$out/results.tsv"
cat /etc/os-release > "$out/os-release"

# --- Check runner -----------------------------------------------------------

say() { printf '%s' "$*" | tr '\t\n' '  ' | cut -c1-1000 > "$work/message"; }
fail() { say "$@"; exit 1; }
warn() { say "$@"; exit 2; }
skip() { say "$@"; exit 3; }
error() { say "$@"; exit 4; }   # the environment broke, not the artifact

# Milliseconds since boot: unlike date, never goes back when the clock is adjusted.
now() { IFS=' .' read -r seconds hundredths _ < /proc/uptime; echo "$seconds${hundredths}0"; }

# check NAME FUNCTION: runs it in a subshell; returns non-zero if it blocks the rest.
check() {
    : > "$work/message"
    printf '\n===== %s =====\n' "$1"
    began="$(now)"
    ( "$2" ) 2>&1
    case $? in
        0) status=pass ;;
        2) status=warn ;;
        3) status=skip ;;
        4) status=error ;;
        *) status=fail ;;
    esac
    printf -- '----- %s: %s %s\n' "$1" "$status" "$(cat "$work/message")"
    printf '%s\t%s\t%s\t%s\n' "$1" "$status" "$(($(now) - began))" \
        "$(cat "$work/message")" >> "$out/results.tsv"
    [ "$status" != fail ] && [ "$status" != error ]
}

# --- Package managers -------------------------------------------------------

pkg_refresh() {
    [ "$RT_FAMILY" != none ] || return 0
    use_ubuntu_mirror
    cache_update || return 1
    case "$RT_FAMILY" in
        apt|dnf) ;;
        # Rolling distributions do not support partial upgrades.
        zypper) zypper --non-interactive dup --no-recommends ;;
        pacman) pacman -Su --noconfirm ;;
        *) echo "Unknown package family: $RT_FAMILY" >&2; return 1 ;;
    esac
}

# Only hard dependencies, so that an undeclared one shows up.
pkg_install() {
    [ $# -gt 0 ] || return 0
    case "$RT_FAMILY" in
        apt) apt-get install -y --no-install-recommends "$@" ;;
        dnf) dnf install -y --setopt=install_weak_deps=False "$@" ;;
        zypper)
            zypper --non-interactive install --no-recommends --allow-unsigned-rpm "$@"
            rc=$?
            # 102/103: reboot or restart suggested. 106: a repository was skipped.
            case $rc in 102|103|106) return 0 ;; *) return "$rc" ;; esac ;;
        pacman) pacman -S --noconfirm --needed "$@" ;;
        *) return 1 ;;
    esac
}

pkg_remove() {
    case "$RT_FAMILY" in
        apt) apt-get purge -y "$RT_PACKAGE" ;;
        dnf) dnf remove -y "$RT_PACKAGE" ;;
        zypper) zypper --non-interactive remove "$RT_PACKAGE" ;;
        *) return 1 ;;
    esac
}

# --- Helpers ----------------------------------------------------------------

# A desktop user's session, without anything from the container's environment.
as_user() {
    runuser -u "$user" -- env -i HOME="$home" USER="$user" LANG=C.UTF-8 \
        PATH=/usr/local/bin:/usr/bin:/bin:/snap/bin XDG_RUNTIME_DIR="$runtime_dir" \
        DISPLAY=:99 GDK_BACKEND=x11 GTK_A11Y=none "$@"
}

# A D-Bus session for one run of the app, with its address left for hand_over.
in_session() {
    # shellcheck disable=SC2016 # expanded inside the session
    as_user dbus-run-session -- sh -c 'echo "$DBUS_SESSION_BUS_ADDRESS" > "$XDG_RUNTIME_DIR/app-bus"; exec "$@"' sh "$@"
}

# Runs the installed app the way the user would, with the given arguments.
app() {
    case "$format" in
        deb|rpm) in_session "$RT_BINARY" "$@" ;;
        tarball) in_session "$home/.local/bin/$RT_BINARY" "$@" ;;
        # There is no FUSE here; see check_fuse.
        appimage) in_session "$home/app.AppImage" --appimage-extract-and-run "$@" ;;
        # /work: there is no document portal here to forward the test file.
        flatpak) in_session flatpak run --user --filesystem="$work":ro "$RT_APP_ID" "$@" ;;
        # snapd needs the session of the user's systemd, to track the app.
        snap) as_user DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime_dir/bus" "$RT_SNAP_NAME" "$@" ;;
    esac
}

# Flatpak asks the system bus about parental controls. This bus starts no services,
# because D-Bus's setuid helper does not work without new privileges.
start_system_bus() {
    mkdir -p /run/dbus
    cat > "$work/system-bus.conf" <<'CONF'
<busconfig>
  <type>system</type>
  <listen>unix:path=/run/dbus/system_bus_socket</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow user="*"/>
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
  </policy>
</busconfig>
CONF
    dbus-daemon --config-file="$work/system-bus.conf" --fork
}

# Runs a command keeping its output in step.log, for reason().
try() {
    { "$@" 2>&1; echo $? > "$work/step.rc"; } | tee "$work/step.log"
    return "$(cat "$work/step.rc")"
}

reason() { grep -iE 'nothing provides|depends:|^error' "$work/step.log" | head -n 3; }

in_flatpak() { command="$1"; shift; as_user flatpak run --user --command="$command" "$RT_APP_ID" "$@"; }

# in_snap COMMAND: a shell command with the Snap's confinement and environment.
in_snap() {
    as_user DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime_dir/bus" snap run --shell "$RT_SNAP_NAME" -c "$1"
}

# Suwayomi-Server is not part of the release. With a FIFO in place of its jar, the app
# finds Java and starts it, and Java waits: the server stays "starting", without
# depending on the network.
fake_server() {
    rm -rf "$data"
    as_user mkdir -p "$data/server" && as_user mkfifo "$data/server/Suwayomi-Server.jar"
}

# A theme with colors of its own: they show on the screen that the app read the file.
save_preferences() {
    as_user mkdir -p "$config" && echo '{"theme": "Dracula"}' | as_user tee "$config/config.json" > /dev/null
}

# wait_for SECONDS COMMAND: repeats it until it succeeds, while the app is running.
wait_for() {
    tries="$1"; shift
    for _ in $(seq "$tries"); do
        "$@" && return 0
        kill -0 "$app_pid" 2> /dev/null || return 1
        sleep 1
    done
    return 1
}

# shows COLOR: it covers at least a twentieth of the screen.
shows() { [ "$(pixels | grep -c "$1\$")" -gt $((screen_w * screen_h / 20)) ]; }

# shows_button: the screen has settled with a button in the accent color, whichever it is: a single
# color, far from gray, in 3000 pixels or more and in the same number half a second later. Of the pages
# that opening a damaged PDF may show, only the error has one ("Try again").
shows_button() {
    [ -n "$(button)" ] && before="$(button)" && sleep 0.5 && [ "$(button)" = "$before" ]
}
button() {
    pixels | cut -c4- | sort | uniq -c | sort -rn | awk '
        BEGIN { for (i = 0; i < 16; i++) value[substr("0123456789abcdef", i + 1, 1)] = i }
        function channel(at) { return value[substr($2, at, 1)] * 16 + value[substr($2, at + 1, 1)] }
        $1 < 3000 { exit }
        {
            r = channel(1); g = channel(3); b = channel(5)
            most = r > g ? r : g; most = most > b ? most : b; least = r < g ? r : g; least = least < b ? least : b
            if (most - least > 96) { print $1, $2; exit }
        }'
}

# Where the app keeps the user's files.
case "$format" in
    flatpak) data="$home/.var/app/$RT_APP_ID/data/$RT_BINARY"; config="$home/.var/app/$RT_APP_ID/config/$RT_BINARY" ;;
    snap) data="$home/snap/$RT_SNAP_NAME/common/.local/share/$RT_BINARY"; config="$home/snap/$RT_SNAP_NAME/current/.config/$RT_BINARY" ;;
    *) data="$home/.local/share/$RT_BINARY"; config="$home/.config/$RT_BINARY" ;;
esac

# Where each format leaves its binary and its share/ directory.
case "$format" in
    deb|rpm) binary="/usr/bin/$RT_BINARY"; share=/usr/share ;;
    tarball) binary="$home/.local/bin/$RT_BINARY"; share="$home/.local/share" ;;
    appimage) binary="$extracted/usr/bin/$RT_BINARY"; share="$extracted/usr/share" ;;
    flatpak)
        deployed="$home/.local/share/flatpak/app/$RT_APP_ID/current/active"
        binary="$deployed/files/bin/$RT_BINARY"; share="$deployed/export/share" ;;
    snap) binary="/snap/$RT_SNAP_NAME/current/usr/bin/$RT_BINARY"; share="/snap/$RT_SNAP_NAME/current/usr/share" ;;
esac
desktop="$share/applications/$RT_APP_ID.desktop"
[ "$format" != snap ] || desktop="/var/lib/snapd/desktop/applications/${RT_SNAP_NAME}_$RT_SNAP_NAME.desktop"
case "$format" in
    flatpak) metainfo="$deployed/files/share/metainfo/$RT_APP_ID.metainfo.xml" ;;
    *) metainfo="$share/metainfo/$RT_APP_ID.metainfo.xml" ;;
esac

# Everything the artifact put on the system, one path per line.
installed_paths() {
    case "$format" in
        deb) dpkg -L "$RT_PACKAGE" ;;
        rpm) rpm -ql "$RT_PACKAGE" ;;
        tarball) find "$home/.local" ;;
        appimage) echo "$home/app.AppImage"; find "$extracted" ;;
        flatpak) find "$deployed/" ;;
        snap) echo "$desktop"; find "/snap/$RT_SNAP_NAME/current/" ;;
    esac
}

# --- Checks -----------------------------------------------------------------

check_environment() {
    pkg_refresh || error "Could not refresh the package index"
    # shellcheck disable=SC2086 # list of package names
    pkg_install $RT_BASE || error "Could not install the basic utilities"
    # shellcheck disable=SC2046 # nothing, or an option and its value
    useradd -m $([ "$format" != snap ] || echo "-u 1000") "$user" || error "Could not create the test user"
    mkdir -p "$runtime_dir" /tmp/.X11-unix && chmod 700 "$runtime_dir" && chmod 1777 /tmp/.X11-unix
    chown "$user" "$runtime_dir" "$work/fb"
    # shellcheck disable=SC2086 # list of package names
    pkg_install $RT_PREREQUISITES || error "Could not install the prerequisites listed in matrix.toml"
    if [ "$format" = flatpak ]; then
        start_system_bus || error "Could not start the system bus"
        # What Flatpak does for every app; a host that forbids it says nothing about the artifact.
        as_user bwrap --unshare-all --ro-bind / / --proc /proc --dev /dev true \
            || error "This host does not allow Flatpak's sandbox inside a container"
    fi
    if [ "$format" = snap ]; then
        snap wait system seed.loaded || error "snapd did not start"
        # Without AppArmor, snapd installs the Snap but confines little.
        snap debug confinement | grep -x strict || error "This system does not offer strict confinement"
        cache_restore_snaps
        loginctl enable-linger "$user" || error "Could not start the user's session"
        for _ in $(seq 20); do [ -S "$runtime_dir/bus" ] && break; sleep 0.5; done
        [ -S "$runtime_dir/bus" ] || error "The user's session bus did not start"
        as_user mkdir "$files" && install -o "$user" -m644 -t "$files" "$work"/sample.* "$work/damaged.pdf" \
            || error "Could not copy the comics"
        snap version
    fi
}

check_metadata() {
    case "$format" in
        deb)
            dpkg-deb --info "$artifact" || fail "dpkg-deb cannot read the package"
            got="$(dpkg-deb -f "$artifact" Package) $(dpkg-deb -f "$artifact" Version) $(dpkg-deb -f "$artifact" Architecture)"
            want="$RT_PACKAGE $RT_VERSION amd64" ;;
        rpm)
            rpm -qip --requires "$artifact" || fail "rpm cannot read the package"
            rpm -K --nosignature "$artifact" || fail "Internal digests do not match"
            got="$(rpm -qp --qf '%{NAME} %{VERSION} %{ARCH}' "$artifact")"
            want="$RT_PACKAGE $RT_VERSION x86_64" ;;
        appimage)
            # ELF header, with the type 2 AppImage signature ("AI\2") at offset 8.
            got="$(od -An -tx1 -N11 "$artifact" | tr -d ' \n')"
            echo "Header: $got"
            case "$got" in 7f454c46????????414902) exit 0 ;; *) fail "Not a type 2 AppImage" ;; esac ;;
        tarball)
            tar -tvf "$artifact" || fail "tar cannot read the file"
            tar -tf "$artifact" | grep -E '^/|(^|/)\.\.(/|$)' && fail "Unsafe paths in the tarball"
            got="$(tar -tf "$artifact" | cut -d/ -f1 | sort -u)"
            case "$got" in *"$RT_VERSION"*) ;; *) fail "The top directory lacks version $RT_VERSION: $got" ;; esac
            [ "$(printf '%s\n' "$got" | wc -l)" = 1 ] || fail "More than one top directory: $got"
            exit 0 ;;
        flatpak)
            as_user flatpak info --user "$RT_APP_ID" || fail "flatpak info failed"
            as_user flatpak info --user --show-metadata "$RT_APP_ID"
            got="$(as_user flatpak info --user --show-ref "$RT_APP_ID")"
            case "$got" in app/"$RT_APP_ID"/x86_64/*) exit 0 ;; *) fail "Unexpected ref: $got" ;; esac ;;
        snap)
            unsquashfs -cat "$artifact" meta/snap.yaml > "$work/snap.yaml" || fail "Cannot read the package"
            cat "$work/snap.yaml"
            got="$(sed -n 's/^\(name\|version\|confinement\): //p' "$work/snap.yaml" | sort | paste -sd ' ' -) $(sed -n '/^architectures:/{n;s/^- //p}' "$work/snap.yaml")"
            want="$(printf '%s\n' "$RT_SNAP_NAME" "$RT_VERSION" strict | sort | paste -sd ' ' -) amd64" ;;
    esac
    [ "$got" = "$want" ] || fail "Expected '$want', got '$got'"
}

# install_file FILE: installs it, or upgrades to it, the way the README says.
install_file() {
    case "$format" in
        deb|rpm) pkg_install "$1" ;;
        tarball)
            rm -rf "$home/bundle"
            as_user mkdir "$home/bundle" && as_user tar -xf "$1" -C "$home/bundle" \
                && as_user sh -c "\"$home\"/bundle/*/install-release.sh" ;;
        appimage)
            # The extraction is only for the static checks; the app runs from the AppImage.
            rm -rf "$extracted"
            as_user install -m755 "$1" "$home/app.AppImage" && cd "$work" \
                && "$home/app.AppImage" --appimage-extract > /dev/null && chmod 755 "$extracted" ;;
        flatpak)
            as_user flatpak remote-add --user --if-not-exists flathub \
                https://dl.flathub.org/repo/flathub.flatpakrepo \
                && cache_use_flatpak "$home/.local/share/flatpak" \
                && as_user sh -c '. /cache.sh; flatpak_only_needed; exec flatpak install --user --noninteractive --or-update "$1"' sh "$1" ;;
        # Not signed by the Store. The base and the GNOME platform come from it.
        snap) snap install --dangerous "$1" ;;
    esac
}

# The Snap Store did not answer: nothing was learned about the Snap.
store_failed() {
    [ "$format" = snap ] && grep -qE 'unexpected HTTP status|cannot (query|download|fetch|refresh)|dial tcp|timeout|connection reset' "$work/step.log"
}

check_install() {
    if ! try install_file "$artifact"; then
        ! store_failed || error "The Snap Store failed: $(tail -n 1 "$work/step.log")"
        fail "Could not install: $(reason)"
    fi
    case "$format" in
        deb) dpkg --verify "$RT_PACKAGE" || fail "dpkg --verify found differences" ;;
        rpm) rpm -V "$RT_PACKAGE" || fail "rpm -V found differences" ;;
    esac
    installed_paths > "$work/installed"
    [ -x "$binary" ] || fail "$binary missing or not executable"
}

check_permissions() {
    bad=""
    while IFS= read -r path; do
        # A symbolic link always shows 777; what counts is the mode of its target.
        [ -e "$path" ] && [ ! -L "$path" ] || continue
        bad="$bad$(find "$path" -maxdepth 0 -perm /6002 -printf '%m %p; ')"
        [ -f "$path" ] || continue   # folders may be the user's own, and private
        bad="$bad$(find "$path" -maxdepth 0 ! -perm -444 -printf '%m %p; ')"
        case "$format" in
            deb|rpm) bad="$bad$(find "$path" -maxdepth 0 \( ! -user root -o ! -group root \) -printf '%u:%g %p; ')" ;;
        esac
        # Flatpak itself marks the shortcuts it exports as executable.
        case "$format $path" in
            flatpak*) ;;
            *.png|*.desktop) bad="$bad$(find "$path" -maxdepth 0 -perm /111 -printf '%m %p; ')" ;;
        esac
    done < "$work/installed"
    [ -z "$bad" ] || fail "Wrong permissions or owner: $bad"
}

check_libraries() {
    case "$format" in
        # The same as "ldd -r", which the runtime does not have.
        flatpak) in_flatpak sh -c "LD_TRACE_LOADED_OBJECTS=1 LD_WARN=1 LD_BIND_NOW=1 /app/bin/$RT_BINARY" > "$work/ldd" 2>&1 ;;
        snap) in_snap "LD_TRACE_LOADED_OBJECTS=1 LD_WARN=1 LD_BIND_NOW=1 \$SNAP/usr/bin/$RT_BINARY" > "$work/ldd" 2>&1 ;;
        appimage) { ldd -r "$binary"; find "$extracted/usr" -name '*.so*' -type f -exec ldd {} +; } > "$work/ldd" 2>&1 ;;
        *) ldd -r "$binary" > "$work/ldd" 2>&1 ;;
    esac
    cat "$work/ldd"
    grep -q 'libgtk-4' "$work/ldd" || fail "Could not list the libraries"
    missing="$(grep -oE "version .* not found|[^[:space:]]+ => not found" "$work/ldd" | sort -u)"
    # A missing library or version also leaves its symbols undefined; show the cause.
    [ -n "$missing" ] || missing="$(grep -oE "undefined symbol: [^[:space:],]+" "$work/ldd" | sort -u)"
    [ -z "$missing" ] || fail "Incompatible or missing: $missing"
    # Forbidden by packaging/licenses/appimage-libraries.tsv: GPL libraries without a
    # linking exception, which would run in Traçô's process.
    if [ "$format" = appimage ]; then
        bad=""
        for name in $RT_FORBIDDEN_LIBRARIES; do
            bad="$bad$(find "$extracted" -name "$name.so*" -printf '%f ')"
        done
        [ -z "$bad" ] || fail "Libraries whose license Traçô's does not allow: $bad"
    fi
}

check_java() {
    case "$format" in
        flatpak) in_flatpak java -version > "$work/java" 2>&1 ;;
        snap) in_snap "java -version" > "$work/java" 2>&1 ;;
        *) as_user java -version > "$work/java" 2>&1 ;;
    esac || { cat "$work/java"; fail "Java does not run"; }
    cat "$work/java"
    major="$(sed -n 's/.* version "\([0-9]*\).*/\1/p' "$work/java" | head -n 1)"
    [ "${major:-0}" -ge "$RT_MIN_JAVA" ] || fail "Java ${major:-unknown}, needs $RT_MIN_JAVA"
    say "Java $major"
}

check_tools() {
    # shellcheck disable=SC2086 # list of package names
    pkg_install $RT_TOOLS || error "Could not install the test tools"
    [ "$format" != snap ] || in_snap true || error "Could not enter the Snap"   # creates the user's folders
    fake_server || error "Could not prepare the server"
    as_user Xvfb :99 -screen 0 "${screen_w}x${screen_h}x24" -fbdir "$work/fb" -nolisten tcp -noreset > "$work/xvfb.log" 2>&1 &
    for _ in $(seq 50); do
        [ -S /tmp/.X11-unix/X99 ] && exit 0
        sleep 0.2
    done
    cat "$work/xvfb.log"
    error "Xvfb did not start"
}

check_desktop() {
    [ -f "$desktop" ] || fail "$desktop missing"
    cat "$desktop"
    desktop-file-validate "$desktop" || fail "desktop-file-validate rejected the shortcut"
    exec_line="$(sed -n 's/^Exec=//p' "$desktop" | head -n 1)"
    # The Desktop Entry spec allows the program in double quotes, with \" \` \$ \\ escaped
    # inside, after undoing the escapes of any string value (install.sh quotes it, so
    # prefixes with spaces work).
    case "$exec_line" in
        \"*) command="$(printf '%s\n' "$exec_line" | sed 's/\\\\/\\/g' |
            sed -n 's/^"\(\([^"\\]\|\\.\)*\)".*/\1/p' | sed -e 's/\\\(.\)/\1/g' -e 's/%%/%/g')" ;;
        *) command="${exec_line%% *}" ;;
    esac
    case "$format" in
        appimage) [ -x "$extracted/usr/bin/$command" ] ;;
        snap) exec_line="${exec_line#env * }"; command="${exec_line%% *}"; as_user sh -c 'command -v "$1"' sh "$command" ;;
        *) as_user sh -c 'command -v "$1"' sh "$command" ;;
    esac || fail "The Exec command does not exist: $command"
    icon_line="$(sed -n 's/^Icon=//p' "$desktop")"
    case "$format" in
        # snapd points to the picture itself.
        snap) [ -f "$icon_line" ] ;;
        *) [ "$icon_line" = "$RT_APP_ID" ] ;;
    esac || fail "Icon is $icon_line"
    icons=0
    for icon in "$share"/icons/hicolor/*/apps/"$RT_APP_ID".png; do
        [ -f "$icon" ] || continue
        icons=$((icons + 1))
        # Width and height in the PNG header, compared with the directory name.
        # shellcheck disable=SC2046 # eight bytes, one per argument
        set -- $(od -An -tu1 -j16 -N8 "$icon")
        size="$(($3 * 256 + $4))x$(($7 * 256 + $8))"
        case "$icon" in */hicolor/"$size"/*) ;; *) fail "$icon is $size" ;; esac
    done
    [ "$icons" -gt 0 ] || fail "No icon installed"
    grep -q "<release version=\"$RT_VERSION\"" "$metainfo" \
        || warn "No AppStream metadata for version $RT_VERSION: software centers show less about the app"
    say "$icons icon sizes"
}

# The screen's pixels, one xxRRGGBB per line; xx is padding, without a fixed value.
pixels() {
    bytes=$((screen_w * screen_h * 4))
    tail -c "$bytes" "$framebuffer" | od -An -v -tx4 -w4
}

window() { as_user xdotool search --onlyvisible --name "$RT_WINDOW_TITLE" 2> /dev/null | head -n 1; }

# start_app LOG [ARGS]: leaves the process in $app_pid and waits for the window.
start_app() {
    app_log="$1"; shift
    app "$@" > "$app_log" 2>&1 &
    app_pid=$!
    for _ in $(seq 60); do
        if ! kill -0 "$app_pid" 2> /dev/null; then
            wait "$app_pid"; rc=$?
            cat "$app_log"
            fail "Exited with code $rc before showing a window: $(tail -n 1 "$app_log")"
        fi
        if [ -n "$(window)" ]; then
            # The name GLib prints in the app's messages: that of the program it ran.
            main="$(main_process)"
            [ -n "$main" ] && basename "$(tr '\0' '\n' < "/proc/$main/cmdline" | head -n 1)" >> "$work/app-names"
            return 0
        fi
        sleep 0.5
    done
    cat "$app_log"
    stop_app
    fail "No window within 30 s"
}

# descendants PID: every process started, directly or not, by PID.
descendants() {
    for child in $(pgrep -P "$1"); do
        echo "$child"
        descendants "$child"
    done
}

# main_process: the app itself among the processes of start_app, whatever its name (the
# AppImage runs it as AppRun.wrapped). Outside the Flatpak, found by the window it owns
# (_NET_WM_PID). In a sandbox GTK does not set it (gdk/x11/gdksurface-x11.c), so there
# Flatpak itself says which process is the sandbox's: the app is its child.
main_process() {
    if [ "$format" = flatpak ]; then
        # An instance stopped with SIGKILL may still be listed: the one wanted has the app.
        for sandbox in $(as_user flatpak ps --columns=child-pid,application | awk -v id="$RT_APP_ID" '$2 == id { print $1 }'); do
            pid="$(pgrep -P "$sandbox" -x "$RT_BINARY" | head -n 1)"
            [ -n "$pid" ] && echo "$pid" && return 0
        done
        return 0
    fi
    if [ "$format" = snap ]; then
        # GTK does not set _NET_WM_PID here either. The first one is the app; before it,
        # "snap run" has the same name, but is another program.
        for pid in $(descendants "$app_pid"); do
            [ "$(readlink "/proc/$pid/exe")" = "$(readlink -f "$binary")" ] && echo "$pid" && return 0
        done
        return 0
    fi
    owner="$(as_user xdotool getwindowpid "$(window)" 2> /dev/null)" || return 0
    # Only if it is one of start_app's: another program could own a window of that name.
    for pid in "$app_pid" $(descendants "$app_pid"); do
        [ "$pid" = "$owner" ] && echo "$pid" && return 0
    done
    return 0
}

# hand_over FILE: opens it in the app already running, as the file manager does: a second
# instance, on the same D-Bus session, gives it the file and ends.
hand_over() {
    if [ "$format" = snap ]; then bus="unix:path=$runtime_dir/bus"; else bus="$(cat "$runtime_dir/app-bus")" || return 1; fi
    case "$format" in
        tarball) set -- "$home/.local/bin/$RT_BINARY" "$1" ;;
        # Not the AppImage itself: on ending, it deletes the extracted files the first one uses.
        appimage) set -- "$extracted/AppRun" "$1" ;;
        flatpak) set -- flatpak run --user --filesystem="$work":ro "$RT_APP_ID" "$1" ;;
        snap) set -- "$RT_SNAP_NAME" "$1" ;;
        *) set -- "$RT_BINARY" "$1" ;;
    esac
    as_user DBUS_SESSION_BUS_ADDRESS="$bus" timeout 30 "$@" >> "$app_log" 2>&1
}

java_runs() { pgrep -u "$user" -x java > /dev/null; }

# leave_reader: closes the document; the library needs the server, so Java starts.
leave_reader() {
    as_user xdotool windowfocus "$(window)" key --clearmodifiers Escape
    wait_for 20 java_runs
}

stop_app() {
    # The whole tree, whatever the names: the app, its PDF helper, dbus-run-session.
    tree="$(descendants "$app_pid")"
    # shellcheck disable=SC2086 # list of PIDs
    kill -KILL $tree "$app_pid" 2> /dev/null
    pkill -KILL -u "$user" -x "$RT_BINARY" 2> /dev/null
    wait "$app_pid" 2> /dev/null
    pkill -KILL -u "$user" -x java 2> /dev/null
    rm -rf /tmp/appimage_extracted_*   # killed by the test, it had no chance to clean up
}

check_launch() {
    start_app "$work/launch.log"
    sleep 3   # a crash right after the first frame also counts
    cp "$framebuffer" "$out/launch.xwd"
    if ! kill -0 "$app_pid" 2> /dev/null; then
        cat "$work/launch.log"
        fail "Crashed after showing the window"
    fi
    colors="$(pixels | sort -u | wc -l)"
    if [ "$colors" -lt 16 ]; then stop_app; fail "Blank window ($colors colors)"; fi

    if ! pgrep -u "$user" -x java; then stop_app; fail "The app did not start Java"; fi

    id="$(window)"
    as_user xdotool windowfocus "$id" key --clearmodifiers ctrl+q
    for _ in $(seq 30); do
        if ! kill -0 "$app_pid" 2> /dev/null; then
            wait "$app_pid"; rc=$?
            cat "$work/launch.log"
            [ "$rc" = 0 ] || fail "Ctrl+Q ended with code $rc"
            sleep 1
            if pgrep -u "$user" -x java; then stop_app; fail "Java kept running after the app exited"; fi
            find /tmp -maxdepth 1 -name 'appimage_extracted_*' > "$work/extractions"
            say "Window drawn ($colors colors), Java started, Ctrl+Q exits cleanly"
            exit 0
        fi
        sleep 0.5
    done
    cat "$work/launch.log"
    stop_app
    fail "Did not exit with Ctrl+Q"
}

# color_pixels RRGGBB: pixels on the screen close to that color (each channel within 10).
color_pixels() {
    pixels | awk -v want="$1" '
        BEGIN {
            digits = "0123456789abcdef"
            for (i = 0; i < 256; i++) value[substr(digits, int(i / 16) + 1, 1) substr(digits, i % 16 + 1, 1)] = i
            r = value[substr(want, 1, 2)]; g = value[substr(want, 3, 2)]; b = value[substr(want, 5, 2)]
        }
        {
            d = value[substr($1, 3, 2)] - r; e = value[substr($1, 5, 2)] - g; f = value[substr($1, 7, 2)] - b
            if (d * d <= 100 && e * e <= 100 && f * f <= 100) n++
        }
        END { print n + 0 }'
}

# wait_page RRGGBB: waits up to 20 s for a page of that color to cover a tenth of the
# screen; leaves the count in $found and the seconds taken in $took.
wait_page() {
    took=0
    while :; do
        found="$(color_pixels "$1")"
        [ "$found" -gt $((screen_w * screen_h / 10)) ] && return 0
        [ "$took" -ge 20 ] && return 1
        sleep 1
        took=$((took + 1))
    done
}

page_gone() { ! shows ff00ff; }

next_page() { as_user xdotool windowfocus "$(window)" key --clearmodifiers Page_Down; }

check_open_file() {
    start_app "$work/open.log" "$files/sample.cbz"
    # The first page is solid magenta: seeing it proves that the app read the
    # archive, decoded the image and drew it.
    for _ in $(seq 20); do
        magenta="$(pixels | grep -c 'ff00ff$')"
        [ "$magenta" -gt $((screen_w * screen_h / 10)) ] && break
        sleep 1
    done
    cp "$framebuffer" "$out/open-file.xwd"
    if [ "$magenta" -le $((screen_w * screen_h / 10)) ]; then
        stop_app
        cat "$work/open.log"
        fail "The comic page did not appear ($magenta pixels)"
    fi
    # A local file does not depend on the server, which only starts once the file is closed.
    sleep 3
    if java_runs; then stop_app; cat "$work/open.log"; fail "Java was started to read a local file"; fi
    leave_reader || {
        ps -u "$user" -o pid,etime,stat,args; ls -l "$data/server"   # not there yet, or not any more?
        stop_app; cat "$work/open.log"
        fail "Java did not start after closing the file"
    }
    # Opened over a server already running, it stays open when Java dies.
    wait_for 10 page_gone || { stop_app; cat "$work/open.log"; fail "The comic did not close with Escape"; }
    hand_over "$files/sample.cbz" || { stop_app; cat "$work/open.log"; error "Could not run the app a second time"; }
    wait_page ff00ff || { stop_app; cat "$work/open.log"; fail "The comic did not open in the running app ($found pixels)"; }
    pkill -KILL -u "$user" -x java || { stop_app; cat "$work/open.log"; fail "Java stopped when a local file was opened"; }
    sleep 3
    left="$(pixels | grep -c 'ff00ff$')"
    cp "$framebuffer" "$out/open-file-no-server.xwd"
    if [ "$left" -le $((screen_w * screen_h / 10)) ]; then
        stop_app
        cat "$work/open.log"
        fail "The comic closed when the server failed ($left pixels left)"
    fi
    # The second page is a TIFF, decoded by the app itself (the AppImage's libtiff has no JBIG).
    next_page
    wait_page "$RT_TIFF_COLOR"; tiff=$?
    cp "$framebuffer" "$out/open-file-tiff.xwd"
    stop_app
    cat "$work/open.log"
    [ "$tiff" = 0 ] || fail "The TIFF page did not appear after Page Down ($found pixels)"
    start_app "$work/rar.log" "$files/sample.cbr"
    wait_page "$RT_RAR_COLOR"; rar=$?
    cp "$framebuffer" "$out/open-file-rar.xwd"
    stop_app
    cat "$work/rar.log"
    [ "$rar" = 0 ] || fail "The page of the RAR (.cbr) did not appear ($found pixels)"
    say "Comic page drawn ($magenta pixels) without starting Java, which starts on closing it; still open when the server fails; TIFF page after Page Down; RAR (.cbr) page"
}

# The PDF has one page for each kind of content (RT_PDF_PAGES: name=color, or name=!reason
# for a malicious page that must fail alone, for that reason). Each one is reached with
# Page Down: seeing its color proves that the renderer decodes that content; the line the
# app logs for a failed page (linux/src/pdf.rs) proves how it failed. Rendering happens in a
# helper process, which logs the memory limit in force; the app's own memory must stay
# far from what the malicious pages ask for.
check_open_pdf() {
    # A damaged PDF shows an error, says why in the log, and leaves the app usable.
    start_app "$work/damaged.log" "$files/damaged.pdf"
    wait_log "$work/damaged.log" "traco: PDF open: damaged"; logged=$?
    # The app writes that line before it draws the error.
    wait_for 15 shows_button; shown=$?
    cp "$framebuffer" "$out/open-damaged-pdf.xwd"
    if ! kill -0 "$app_pid" 2> /dev/null || [ -z "$(window)" ]; then
        cat "$work/damaged.log"
        fail "The app closed on a damaged PDF"
    fi
    stop_app
    if [ "$logged" != 0 ]; then
        cat "$work/damaged.log"
        fail "The damaged PDF did not fail as damaged"
    fi
    if [ "$shown" != 0 ]; then
        cat "$work/damaged.log"
        fail "The app did not show the error of the damaged PDF"
    fi

    start_app "$work/pdf.log" "$files/sample.pdf"
    report=""
    number=0
    for page in $RT_PDF_PAGES; do
        number=$((number + 1))
        name="${page%%=*}"
        expected="${page#*=}"
        case "$expected" in
            !*)
                # The helper's own limit of 20 s, and some margin.
                if ! wait_log "$work/pdf.log" "traco: PDF page $number: ${expected#!}" 25; then
                    stop_app
                    cat "$work/pdf.log"
                    fail "The page '$name' did not fail as ${expected#!}: $(grep "traco: PDF page $number:" "$work/pdf.log" | head -n 1)"
                fi
                if ! kill -0 "$app_pid" 2> /dev/null || [ -z "$(window)" ]; then
                    cat "$work/pdf.log"
                    fail "The app closed on the page '$name'"
                fi
                report="$report $name: ${expected#!};" ;;
            *)
                if wait_page "$expected"; then
                    report="$report $name: ${took}s;"
                else
                    cp "$framebuffer" "$out/open-pdf-$name.xwd"
                    stop_app
                    cat "$work/pdf.log"
                    fail "The PDF page '$name' did not appear ($found pixels of $expected)"
                fi ;;
        esac
        next_page
    done
    cp "$framebuffer" "$out/open-pdf.xwd"
    main="$(main_process)"
    peak="$(awk '/^VmHWM:/ { print int($2 / 1024) }' "/proc/$main/status" 2> /dev/null)"
    stop_app
    cat "$work/pdf.log"
    # Only the malicious pages may have failed.
    number=0
    for page in $RT_PDF_PAGES; do
        number=$((number + 1))
        case "${page#*=}" in !*) continue ;; esac
        if grep -q "traco: PDF page $number:" "$work/pdf.log"; then
            fail "The page '${page%%=*}' failed: $(grep "traco: PDF page $number:" "$work/pdf.log" | head -n 1)"
        fi
    done
    limit="$(sed -n 's/^traco: PDF helper started, address space limited to \([0-9]*\) MiB$/\1/p' "$work/pdf.log" | head -n 1)"
    [ -n "$limit" ] || fail "The PDF helper did not report its memory limit"
    [ -n "$peak" ] || fail "Could not read the app's memory"
    [ "$peak" -lt 1024 ] || fail "The app itself reached $peak MiB: the PDF was not isolated"
    say "PDF pages:$report helper limited to $limit MiB; app's peak memory $peak MiB"
}

# wait_log FILE TEXT [SECONDS]: waits for a line of FILE that starts with TEXT.
wait_log() {
    for _ in $(seq "${3:-10}"); do
        grep -q "^$2" "$1" 2> /dev/null && return 0
        sleep 1
    done
    grep -q "^$2" "$1" 2> /dev/null
}

check_runtime_log() {
    cat "$work/launch.log" "$work/open.log" "$work/rar.log" "$work/damaged.log" "$work/pdf.log" > "$work/runtime.log" 2> /dev/null
    cat "$work/runtime.log"
    fatal="$(grep -Ei 'panicked|segmentation fault|core dumped|symbol lookup error|error while loading shared' "$work/runtime.log" | head -n 3)"
    [ -z "$fatal" ] || fail "$fatal"
    # Only the app's: services started by D-Bus write to the same output. The app's name
    # was recorded by start_app, from its process; it differs between formats.
    [ -s "$work/app-names" ] || fail "The app's process was never found (see start_app)"
    names="$(sort -u "$work/app-names" | sed 's/[.]/[.]/g' | paste -sd '|' -)"
    messages="$(grep -E "^\(($names):[0-9]+\): [^ ]*-(CRITICAL|WARNING) \*\*" "$work/runtime.log")"
    # Messages that only the test containers cause, each for a known reason: no D-Bus
    # machine ID, no desktop portal. Anything else is a problem of the app or its package.
    environment='Unable to load /var/lib/dbus/machine-id|Creating a portal monitor failed: .*No such interface .org[.]freedesktop[.]portal[.]'
    problems="$(printf '%s\n' "$messages" | grep -vE "$environment" | grep .)"
    [ -z "$problems" ] || fail "$(printf '%s\n' "$problems" | wc -l) warnings or errors from the app, such as: $(printf '%s\n' "$problems" | head -n 1)"
    known="$(printf '%s\n' "$messages" | grep -E "$environment")"
    [ -z "$known" ] || warn "$(printf '%s\n' "$known" | wc -l) messages caused by the container (no machine ID or portal), such as: $(printf '%s\n' "$known" | head -n 1)"
}

check_fuse() {
    skip "Mounting the AppImage needs the host's FUSE; only --appimage-extract-and-run was tested"
}

check_sandbox() {
    skip "Portals and sandbox confinement need a full desktop session, not a container"
}

# One line for each process of the Snap: which one, its AppArmor profile and seccomp mode.
process_confinement() {
    for pid in $(pgrep -u "$user" -x "$RT_BINARY|java"); do
        case "$(readlink "/proc/$pid/exe") $(tr '\0' ' ' < "/proc/$pid/cmdline")" in
            "/snap/$RT_SNAP_NAME/"*/java*) name=java ;;
            "/snap/$RT_SNAP_NAME/"*--pdf-worker*) name=helper ;;
            "/snap/$RT_SNAP_NAME/"*) name=app ;;
            *) continue ;;
        esac
        label="$(tr -d '\0' < "/proc/$pid/attr/current")" && seccomp="$(awk '/^Seccomp:/ { print $2 }' "/proc/$pid/status")" \
            && [ -n "$label" ] && [ -n "$seccomp" ] && echo "$name $label seccomp=$seccomp"
    done
}

# What strict confinement lets the app do, tried from inside it, and what it must not.
check_confinement() {
    snap list "$RT_SNAP_NAME"
    snap connections "$RT_SNAP_NAME" | tee "$work/connections"
    snap list "$RT_SNAP_NAME" | tail -n 1 | grep -qE 'devmode|classic|jailmode' && fail "Not installed with strict confinement"
    connected="$(awk 'NR > 1 && $2 != "-" && $3 != "-" { sub(/.*:/, "", $2); print $2 }' "$work/connections" | sort | paste -sd ' ' -)"
    [ "$connected" = "$RT_SNAP_PLUGS" ] || fail "Connected by default: $connected; expected: $RT_SNAP_PLUGS"

    # The app, Java and the PDF helper. Watched from the start: the helper ends as soon as
    # it prepares one of the malicious pages.
    while :; do process_confinement; sleep 0.05; done > "$work/processes" 2> /dev/null &
    watcher=$!
    start_app "$work/confined.log" "$files/sample.pdf"
    wait_page ff00ff
    sleep 2
    leave_reader
    sleep 1
    kill "$watcher"
    stop_app
    sort -u "$work/processes" | tee "$work/processes.unique"
    for name in app helper java; do
        grep -q "^$name " "$work/processes.unique" || fail "Did not see the process: $name"
    done
    bad="$(grep -vE "^[a-z]+ snap\.$RT_SNAP_NAME\.$RT_SNAP_NAME \(enforce\) seccomp=2\$" "$work/processes.unique")"
    [ -z "$bad" ] || fail "Not confined: $bad"

    as_user mkdir -p "$home/.ssh" && echo secret | as_user tee "$home/.ssh/id_test" > /dev/null
    mkdir -p "/media/$user/disk" && echo comic > "/media/$user/disk/comic" && chmod -R a+rX "/media/$user"
    in_snap "cat '$files/sample.cbz' > /dev/null" || fail "Cannot read the user's folders"
    for denied in "cat $home/.ssh/id_test" "cat $home/.bashrc" "cat $work/sample.cbz" "cat /media/$user/disk/comic" \
        "touch /usr/bin/x" "touch \$SNAP/x" "ls /root" "cat /etc/shadow"; do
        in_snap "$denied" > /dev/null 2>&1 && fail "Allowed inside the Snap: $denied"
    done
    snap connect "$RT_SNAP_NAME:removable-media" || fail "Could not connect removable-media"
    in_snap "cat /media/$user/disk/comic" || fail "removable-media connected, but the disk is not readable"
    snap disconnect "$RT_SNAP_NAME:removable-media"
    rm -rf "/media/${user:?}" "$home/.ssh"
    say "Strict: the app, Java and the PDF helper run under AppArmor and seccomp; hidden files, other folders and disks refused. Connected: $connected"
}

# What the confinement refused in the whole test, for whoever reads the log.
denials() {
    journalctl --boot --no-pager --output cat _TRANSPORT=audit + _TRANSPORT=kernel 2> /dev/null \
        | grep -E "(DENIED|type=1326).*snap\.$RT_SNAP_NAME\." \
        | sed -E 's/.*(apparmor="DENIED".*|type=1326.*)/\1/; s/ (pid|ino|ses|auid|fsuid|ouid|uid|gid|ip|peer_pid)=[^ ]*//g; s#/proc/[0-9]+#/proc/PID#g; s/audit\([^)]*\): //' \
        | sort | uniq -c | sort -rn | head -n 60
}

# The app as a Wayland client only, on a compositor without a screen.
check_wayland() {
    pkg_install sway grim xwayland- > "$work/compositor.log" 2>&1 \
        || { cat "$work/compositor.log"; error "Could not install the compositor"; }
    printf 'xwayland disable\noutput HEADLESS-1 resolution %sx%s\n' "$screen_w" "$screen_h" > "$work/sway.conf"
    chmod 644 "$work/sway.conf"
    wayland() { as_user env -u DISPLAY WAYLAND_DISPLAY=wayland-1 GDK_BACKEND=wayland DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime_dir/bus" "$@"; }
    as_user env -u DISPLAY WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 sway -c "$work/sway.conf" > "$work/sway.log" 2>&1 &
    for _ in $(seq 50); do [ -S "$runtime_dir/wayland-1" ] && break; sleep 0.2; done
    [ -S "$runtime_dir/wayland-1" ] || { cat "$work/sway.log"; error "The compositor did not start"; }
    wayland "$RT_SNAP_NAME" "$files/sample.cbz" > "$work/wayland.log" 2>&1 &
    app_pid=$!
    shown=0
    for _ in $(seq 30); do
        wayland grim -t ppm - > "$work/wayland.ppm" 2> /dev/null
        shown="$(tail -c $((screen_w * screen_h * 3)) "$work/wayland.ppm" | od -An -v -tx1 -w3 | grep -c 'ff 00 ff')"
        [ "$shown" -gt $((screen_w * screen_h / 10)) ] && break
        sleep 1
    done
    # Written by root: the user has no access to $out.
    wayland grim -t png - > "$out/wayland.png"
    stop_app
    pkill -u "$user" -x sway
    cat "$work/wayland.log"
    [ "$shown" -gt $((screen_w * screen_h / 10)) ] || fail "The comic page did not appear on Wayland ($shown pixels)"
    # Only evidence, but a report without it, or with half of it, would mislead: signature,
    # size of the screen and end of the PNG.
    head="$(od -An -v -tx1 -N24 "$out/wayland.png" | tr -d ' \n')"
    tail="$(tail -c 8 "$out/wayland.png" | od -An -v -tx1 | tr -d ' \n')"
    [ "$head $tail" = "89504e470d0a1a0a0000000d49484452$(printf '%08x%08x' "$screen_w" "$screen_h") 49454e44ae426082" ] \
        || { rm -f "$out/wayland.png"; error "The page appeared, but the screenshot could not be taken"; }
    say "Comic page drawn on Wayland, without X11 ($shown pixels); screenshot of $(wc -c < "$out/wayland.png") bytes"
}

check_uninstall() {
    case "$format" in
        deb|rpm) pkg_remove || fail "$RT_FAMILY could not remove the package" ;;
        # The commands from the README.
        tarball) as_user sh -c "rm -f ~/.local/bin/$RT_BINARY ~/.local/share/applications/$RT_APP_ID.desktop \
            ~/.local/share/metainfo/$RT_APP_ID.metainfo.xml ~/.local/share/icons/hicolor/*/apps/$RT_APP_ID.png && rm -rf ~/.local/share/doc/traco" && rm -rf "$home/bundle" ;;
        appimage) rm -f "$home/app.AppImage" && rm -rf "$extracted" ;;
        flatpak) as_user dbus-run-session -- flatpak uninstall --user --noninteractive --delete-data "$RT_APP_ID" || fail "flatpak uninstall failed" ;;
        snap) snap remove --purge "$RT_SNAP_NAME" || fail "snap remove failed" ;;
    esac
}

check_residue() {
    # Preferences and data are the user's: a package must not delete them.
    # flatpak/repo: Flatpak's own records, where it keeps empty folders.
    # runtime_dir: kept in memory, the system clears it at logout.
    # /run/snapd, snap-private-tmp/*/.snap: snapd's own lock and empty mount points, in memory.
    left="$(find / \( -path /proc -o -path /sys -o -path /dev -o -path "$work" -o -path "$out" -o -path /artifact -o -path /previous -o -path '/tmp/appimage_extracted_*' \
        -o -path "$home/.config/$RT_BINARY" -o -path "$home/.local/share/$RT_BINARY" -o -path "$home/.cache/$RT_BINARY" \
        -o -path "$home/.local/share/flatpak/repo" -o -path "$runtime_dir" \
        -o -path /run/snapd -o -path '/tmp/snap-private-tmp/*/tmp/.snap' \) -prune \
        -o \( -name "$RT_BINARY" -o -name "${RT_BINARY}[-_.]*" -o -name "$RT_APP_ID*" \) -print 2> /dev/null)"
    # Files only: directories may be shared with other packages.
    # The indexes that the desktop tools generate are shared too.
    left="$left$(while IFS= read -r path; do
        case "$path" in *.cache) continue ;; esac
        [ -f "$path" ] && printf '\n%s' "$path"
    done < "$work/installed")"
    [ -z "$left" ] || fail "Left behind: $left"
    [ ! -s "$work/extractions" ] \
        || warn "The app left nothing, but the AppImage runtime kept what --appimage-extract-and-run extracted: $(cat "$work/extractions")"
}

# The app downloads and starts the real server. Nothing here reaches outside the container
# except that download.
check_server() {
    pkg_install curl ca-certificates || error "Could not install curl"
    # The app downloads from GitHub's releases; without them, the failure would not be the app's.
    curl --silent --show-error --fail --head --max-time 30 --output /dev/null \
        https://github.com/Suwayomi/Suwayomi-Server/releases || error "GitHub did not answer"
    rm -rf "$data"
    save_preferences && as_user mkdir -p "$data/data/local/Sample Manga" \
        && as_user cp "$work/sample.cbz" "$data/data/local/Sample Manga/Chapter 1.cbz" || error "Could not prepare the manga"

    start_app "$work/server.log"
    if ! wait_for 300 ask '{ aboutServer { version } }'; then
        cat "$work/server.log" "$data/data/server.log"
        ps -u "$user" -o pid,etime,stat,args; ls -l "$data/server"   # still downloading, or did Java not answer?
        cp "$framebuffer" "$out/server.xwd"; stop_app; fail "The server did not answer within 300 s"
    fi
    version="$(sed 's/.*"version":"\([^"]*\)".*/\1/' "$work/answer")"
    # The sidebar's color in Dracula, which only appears on the main screen.
    wait_for 30 shows 21222c; main=$?
    cp "$framebuffer" "$out/server.xwd"
    ask 'mutation { fetchSourceManga(input: {source: "0", type: POPULAR, page: 1}) { mangas { title } } }'
    cat "$work/answer"
    as_user xdotool windowfocus "$(window)" key --clearmodifiers ctrl+q
    for _ in $(seq 30); do pgrep -u "$user" -x java > /dev/null || break; sleep 1; done
    pgrep -u "$user" -x java > /dev/null; running=$?
    stop_app
    [ "$main" = 0 ] || fail "The app did not open its main screen with the server ready"
    grep -q 'Sample Manga' "$work/answer" || fail "The server did not list the local manga"
    [ "$running" != 0 ] || fail "The server kept running after the app exited"
    say "Suwayomi-Server $version downloaded, started, listed a local manga and stopped with the app"
}

# ask QUERY: leaves the server's answer in $work/answer; fails without data.
ask() {
    curl --silent --max-time 10 --header 'Content-Type: application/json' --output "$work/answer" \
        --data "{\"query\": \"$(printf '%s' "$1" | sed 's/"/\\"/g')\"}" http://127.0.0.1:4567/api/graphql \
        && grep -q '"data":{' "$work/answer"
}

# For when no previous release has a Snap with this name: an older revision made from the artifact, with another
# version and a program that differs only in bytes after its end.
older_snap() {
    RT_PREVIOUS="$work/${RT_BINARY}-0.0.1-local.snap"
    rm -rf "$work/older"
    unsquashfs -q -n -d "$work/older" "$artifact" && sed -i 's/^version: .*/version: 0.0.1/' "$work/older/meta/snap.yaml" \
        && echo older >> "$work/older/usr/bin/$RT_BINARY" && snap pack "$work/older" "$work" --filename="$(basename "$RT_PREVIOUS")" \
        && rm -rf "$work/older"
}

check_upgrade() {
    [ -n "${RT_UPGRADE:-}" ] || skip "Not requested: --no-upgrade"
    made=
    # The Snap of 1.0.0 is called "traco": to snapd, it is another program, and not an older revision.
    if [ "$format" = snap ] && [ -n "${RT_PREVIOUS:-}" ] \
        && ! unsquashfs -cat "$RT_PREVIOUS" meta/snap.yaml | grep -qx "name: $RT_SNAP_NAME"; then
        RT_PREVIOUS=
    fi
    if [ "$format" = snap ] && [ -z "${RT_PREVIOUS:-}" ]; then
        older_snap > "$work/older.log" 2>&1 || { cat "$work/older.log"; error "Could not make an older revision"; }
        made=" (made from this file: no previous release has a Snap with this name)"
    fi
    [ -n "${RT_PREVIOUS:-}" ] || skip "No previous release has this format"
    from="$(basename "$RT_PREVIOUS")"
    if ! try install_file "$RT_PREVIOUS"; then
        # Made here, from a file that had just been installed: nothing justifies it.
        [ -z "$made" ] || fail "The older revision$made could not be installed: $(reason)"
        skip "$from cannot be installed here: $(reason)"
    fi
    [ "$format" != snap ] || in_snap true   # creates the user's folders
    fake_server && save_preferences && echo history | as_user tee "$data/data.test" > /dev/null \
        || error "Could not prepare the user's files"
    before="$(cksum "$config/config.json" "$data/data.test")"
    old="$(cksum < "$binary")"

    try install_file "$artifact" || fail "Could not upgrade from $from: $(reason)"
    [ "$(cksum < "$binary")" != "$old" ] || fail "The upgrade from $from kept the old program"
    [ "$(cksum "$config/config.json" "$data/data.test")" = "$before" ] || fail "The upgrade changed the user's files"
    start_app "$work/upgrade.log"
    wait_for 15 shows 282a36; themed=$?   # Dracula's background
    cp "$framebuffer" "$out/upgrade.xwd"
    stop_app
    cat "$work/upgrade.log"
    [ "$themed" = 0 ] || fail "The app opened without the saved preferences"
    say "Upgraded from $from$made; preferences and data kept"
}

# --- Linters ----------------------------------------------------------------

# Advisory: a linter that cannot run is skipped and does not fail the release.
check_lint() {
    pkg_refresh || skip "Could not refresh the package index"
    # shellcheck disable=SC2086 # list of package names
    pkg_install $RT_PREREQUISITES || skip "Could not install the linter"
    case "$format" in
        deb) lintian --tag-display-limit 0 "$artifact" ;;
        rpm) rpmlint "$artifact" ;;
        flatpak)
            cd "$work" && ostree init --mode=archive --repo=repo \
                && flatpak build-import-bundle repo "$artifact" || skip "Could not import the bundle"
            flatpak-builder-lint repo repo ;;
        # The checks of the Snap Store.
        snap)
            snap wait system seed.loaded
            cache_restore_snaps
            snap install review-tools || skip "Could not install the linter"
            mkdir -p /root/snap/review-tools/common && cp "$artifact" /root/snap/review-tools/common/
            review-tools.snap-review "/root/snap/review-tools/common/$(basename "$artifact")" ;;
        tarball)
            tar -xf "$artifact" -C "$work" || skip "Extraction failed"
            shellcheck "$work"/*/install-release.sh
            linted=$?
            appstreamcli validate --no-net "$work"/*/share/metainfo/*.xml && (exit "$linted") ;;
    esac > "$work/lint.log" 2>&1
    rc=$?
    cat "$work/lint.log"
    [ "$rc" -lt 126 ] || skip "The linter could not run (code $rc)"
    # Lines of snap-review, lintian and rpmlint, ShellCheck and flatpak-builder-lint.
    findings="$(grep -E '^ - [a-z0-9-]+:|(^|: )[EW]: |SC[0-9]+ \(|^        "[A-Za-z0-9._-]+",?$' "$work/lint.log" \
        | sed 's/^[[:space:]^-]*//; s/$/;/')"
    [ "$rc" = 0 ] && [ -z "$findings" ] || warn "Exit code $rc: $findings"
}

# --- Sequence ---------------------------------------------------------------

# A virtual machine has already received the files of the test by the network.
received_before="$(received)"
# Of the machine or, in a container, of the computer: /proc is of the system that runs it.
available() { awk '/^MemAvailable/{ print int($2 / 1024) }' /proc/meminfo; }
available_before="$(available)"

# For the report and the cache of the host; no result depends on it.
leave_downloads() {
    cache_save_packages
    [ "$format" != snap ] || cache_save_snaps
}

# The sums of the results, for the host to tell what arrived whole if the copy fails. The last
# line says that the list itself is whole.
leave_results() {
    echo $(($(received) - received_before)) > "$out/received"
    echo "$(nproc) processors, $(available) of $(awk '/^MemTotal/{ print int($2 / 1024) }' /proc/meminfo) MiB of memory available at" \
        "the end ($available_before at the start), $(df --output=avail -m / | tail -n 1) MiB of disk free" > "$out/computer"
    (cd "$out" && for file in *; do [ ! -f "$file" ] || sha256sum "$file"; done; echo complete) > "$work/results.sums"
    mv "$work/results.sums" "$out/"
}
trap 'leave_results; leave_downloads > "$work/cache.log" 2>&1 || cat "$work/cache.log"' EXIT

if [ "$mode" = lint ]; then
    check lint check_lint
    exit 0
fi

check environment check_environment || exit 0
# A bundle only shows its metadata once installed.
[ "$format" = flatpak ] || check metadata check_metadata
check install check_install || exit 0
[ "$format" != flatpak ] || check metadata check_metadata
check permissions check_permissions
check libraries check_libraries
check java check_java
launched=
if check tools check_tools; then
    check desktop check_desktop
    # A failed launch makes the checks that open the app meaningless, the upgrade
    # included; the host reports them as not run.
    if check launch check_launch; then
        launched=1
        check open-file check_open_file
        check open-pdf check_open_pdf
        check runtime-log check_runtime_log
        [ -z "${RT_SERVER:-}" ] || check server check_server
    fi
fi
[ "$format" != appimage ] || check fuse check_fuse
[ "$format" != flatpak ] || check sandbox check_sandbox
if [ "$format" = snap ] && [ -n "$launched" ]; then
    check confinement check_confinement
    check wayland check_wayland
    printf '\n===== refused by the confinement =====\n'; denials
fi
check uninstall check_uninstall || exit 0
check residue check_residue
[ -z "$launched" ] || check upgrade check_upgrade
exit 0
