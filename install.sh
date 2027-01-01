#!/usr/bin/env bash
# Install passwordless (face-based) sudo via Howdy on linux-surface (Intel IPU3).
#
# What it does:
#   1. Installs required packages (repo + AUR)
#   2. Camera selector (Back RGB / Front IR / Front RGB; IR via raw IPU3 path)
#   3. Installs loopback kernel-module config, udev rule, bridge script + user unit
#   4. Installs the Python-3 PAM module (on-demand camera bridge) into Howdy
#   5. Wires Howdy into /etc/pam.d/sudo (face first, password fallback)
#
# After install: run `sudo howdy add` to enroll your face, then test with
# `sudo -k && sudo -v`.
#
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
	echo "Run with sudo." >&2
	exit 1
fi

# Target user: normally the sudo invoker. Deliberately no UID-1000 guess:
# when SUDO_USER is absent (su -, direct root shell, CI) the desktop user
# is unknown and this script grants sudoers access, adjusts groups and
# writes into the target's home, so guessing could modify the wrong
# account silently (issue #79). Pass TARGET_USER=<name> explicitly for
# root-session installs.
REAL_USER="${SUDO_USER:-${TARGET_USER:-}}"
[ -n "$REAL_USER" ] || {
	echo "Cannot determine target user." >&2
	echo "Run via sudo (so SUDO_USER is set), or pass TARGET_USER=<username>." >&2
	exit 1
}
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
# A failed lookup (SSSD/LDAP hiccup, unknown uid) would otherwise leave
# REAL_HOME empty and silently create root-owned paths outside any home.
[ -n "$REAL_HOME" ] || { echo "Cannot determine home directory for user: $REAL_USER" >&2; exit 1; }
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
TS=$(date +%Y%m%d-%H%M%S)

echo ">> User: $REAL_USER ($REAL_HOME)"

# ---------------------------------------------------------------- packages
echo ">> Installing packages..."
pacman -Q howdy &>/dev/null || omarchy pkg aur add howdy || {
	echo "howdy not installed; install it (AUR) plus python-dlib and re-run." >&2
	exit 1
}
pacman -Q pam-python-git &>/dev/null || omarchy pkg aur add pam-python-git
pacman -Q v4l2loopback-dkms &>/dev/null || omarchy pkg aur add v4l2loopback-dkms
pacman -Q gst-plugins-good &>/dev/null || pacman -S --noconfirm --needed gst-plugins-good

# ------------------------------------------------- camera selector
# Surface camera anatomy (see scripts/camera-probe.sh):
#   Back RGB   ov8865 (\_SB_.PCI0.I2C3.CAMR) - rear camera, has autofocus
#   Front IR   ov7251 (\_SB_.PCI0.I2C2, raw IPU3 path) - mono IR camera;
#              NOT registered with libcamera, fed via the raw CIO2 path.
#              Its STROBE pad drives the 850 nm flood emitter directly
#              (needs the patched ov7251 module from kernel-patches/).
#   Front RGB  ov5693 (\_SB_.PCI0.I2C2.CAMF) - user-facing camera
echo ">> Camera selection:"
cat <<'MENU'
  1) Front IR   (ov7251)  [default, recommended]
        Mono IR sensor, like Windows Hello. The 850 nm flood emitter is
        driven from the sensor's STROBE pad via the patched ov7251
        kernel module (see kernel-patches/ - run its build script once
        after each kernel update). Works in complete darkness.
  2) Front RGB  (ov5693)  - the user-facing camera
        WARNING: RGB face auth is lighting-dependent and generally less
        reliable than IR; expect more password fallbacks in dim rooms.
  3) Back RGB   (ov8865)  - the rear camera (has autofocus)
        WARNING: awkward angle (you cannot face it while typing), and
        RGB face auth is lighting-dependent and less reliable than IR.
MENU
printf 'Choose [1/2/3, default 1]: '
read -r CAM_CHOICE || CAM_CHOICE=1
CAM_CHOICE=${CAM_CHOICE:-1}
case "$CAM_CHOICE" in
	1) CAM_MODE=ir ;;
	2) CAM_MODE=rgb; CAMERA_NAME='\_SB_.PCI0.I2C2.CAMF' ;;
	3) CAM_MODE=rgb; CAMERA_NAME='\_SB_.PCI0.I2C3.CAMR' ;;
	*) echo "Invalid choice." >&2; exit 1 ;;
esac
if [ "$CAM_MODE" = rgb ]; then
	echo ">> WARNING: RGB authentication selected - accuracy is lighting-dependent"
	echo "   and lower than IR. Keep your password fallback handy."
	sleep 2
fi

cat > /etc/howdy-camera-bridge.conf <<EOF
# Camera feed mode for the Howdy loopback bridge (/dev/video20):
#   ir  - front IR camera (ov7251) via the raw IPU3 path (/dev/video12)
#   rgb - libcamera camera via gstreamer (libcamerasrc)
BRIDGE_MODE='$CAM_MODE'
EOF
if [ "$CAM_MODE" = rgb ]; then
	# gst-launch property syntax eats one level of backslashes -> double them
	CAM_ESC=$(printf '%s' "$CAMERA_NAME" | sed 's/\\/\\\\/g')
	echo "CAMERA_NAME='$CAM_ESC'" >> /etc/howdy-camera-bridge.conf
fi
echo ">> Selected mode: $CAM_MODE"

# ------------------------------------------------------------- /etc config
echo ">> Installing loopback module config..."
install -Dm644 "$REPO_DIR/etc/modules-load.d/v4l2loopback.conf" /etc/modules-load.d/v4l2loopback.conf
install -Dm644 "$REPO_DIR/etc/modprobe.d/v4l2loopback.conf"     /etc/modprobe.d/v4l2loopback.conf
install -Dm644 "$REPO_DIR/etc/udev/rules.d/99-howdy-loopback.rules" /etc/udev/rules.d/99-howdy-loopback.rules

modprobe -r v4l2loopback 2>/dev/null || true
# A failed load (DKMS not built for the new kernel, secure boot blocking an
# unsigned module, module missing) must not abort the install under set -e:
# everything installed so far is harmless without the module, and a warning
# lets the remaining wiring (bridge, unit, sudoers, PAM) still land (issue #51).
modprobe v4l2loopback || \
	echo ">> WARNING: failed to load v4l2loopback; the bridge will not work until the module loads (reboot or rebuild DKMS)" >&2
udevadm control --reload 2>/dev/null || \
	echo ">> WARNING: udevadm control --reload failed; continuing" >&2
udevadm trigger /dev/video20 2>/dev/null || true
sleep 1
if [ -e /dev/video20 ]; then
	echo ">> /dev/video20 is up"
else
	# Loud but non-fatal: aborting here would leave a half-applied system
	# (PAM stacks unwired) after all module/udev state was already written.
	echo ">> WARNING: /dev/video20 missing after modprobe; face auth will not work until the v4l2loopback module loads" >&2
fi

# ------------------------------------------------- bridge script + user unit
echo ">> Installing bridge script and user unit..."
if [ "$CAM_MODE" = ir ]; then
	# Record the mode before installing the IR artifacts so a partial
	# install is still cleaned up by uninstall.sh.
	printf '%s\n' "$CAM_MODE" > /etc/howdy-camera-mode
	install -Dm755 "$REPO_DIR/bridge/howdy-camera-ir-bridge.sh" /usr/local/bin/howdy-camera-bridge.sh
	install -Dm755 "$REPO_DIR/bridge/howdy-camera-ir-setup.sh" /usr/local/bin/howdy-camera-ir-setup.sh
	install -Dm755 "$REPO_DIR/bridge/howdy-camera-ir-stream.py" /usr/local/bin/howdy-camera-ir-stream.py
	# The user-unit bridge needs to run the root setup helper without a
	# password prompt (PAM can't interact). Rule is limited to this script
	# and the installing user.
	install -d -m755 /etc/sudoers.d
	# Write to a temp file, validate, then move into place atomically: a
	# failed/truncated write (disk full, FS error) directly to the final
	# path aborts under set -e before the visudo cleanup runs, leaving a
	# broken file in /etc/sudoers.d that can make sudo refuse to work
	# system-wide (issue #60).
	IR_SUDOERS=$(mktemp /etc/sudoers.d/.howdy-ir.XXXXXX)
	if printf '%s ALL=(root) NOPASSWD: /usr/local/bin/howdy-camera-ir-setup.sh\n' "$REAL_USER" \
		> "$IR_SUDOERS" \
		&& chmod 440 "$IR_SUDOERS" \
		&& visudo -c -f "$IR_SUDOERS"; then
		mv "$IR_SUDOERS" /etc/sudoers.d/howdy-camera-ir-setup
	else
		rm -f "$IR_SUDOERS"
		echo "sudoers drop-in write or validation failed; removing." >&2
		exit 1
	fi
else
	# Install the replacement bridge before touching anything IR: a failed
	# install must not leave the system with the IR helpers already deleted
	# and no working bridge (issue #57).
	install -Dm755 "$REPO_DIR/bridge/howdy-camera-bridge.sh" /usr/local/bin/howdy-camera-bridge.sh
	# Switching to RGB (or reinstalling in RGB mode): the IR helpers and the
	# NOPASSWD sudoers rule are never used in this mode and would otherwise
	# survive uninstall as "untracked leftovers" (issue #39).
	for artifact in /etc/sudoers.d/howdy-camera-ir-setup \
		/usr/local/bin/howdy-camera-ir-bridge.sh \
		/usr/local/bin/howdy-camera-ir-setup.sh \
		/usr/local/bin/howdy-camera-ir-stream.py; do
		if [ -e "$artifact" ]; then
			rm -f "$artifact"
			echo ">> Removed stale IR artifact: $artifact"
		fi
	done
	# Record the mode only once the IR artifacts are gone, so uninstall.sh
	# never sees "rgb" while IR leftovers remain.
	printf '%s\n' "$CAM_MODE" > /etc/howdy-camera-mode
fi
# /dev/video20 is root:video (0660) and, in IR mode, so is the capture node:
# make sure the user is in the group (takes effect on next login).
id -nG "$REAL_USER" | grep -qw video || usermod -aG video "$REAL_USER"
install -d -m755 "$REAL_HOME/.config/systemd/user"
if [ "$CAM_MODE" = ir ]; then
	install -m644 "$REPO_DIR/systemd/user/howdy-camera-bridge-ir.service" \
		"$REAL_HOME/.config/systemd/user/howdy-camera-bridge.service"
else
	install -m644 "$REPO_DIR/systemd/user/howdy-camera-bridge.service" \
		"$REAL_HOME/.config/systemd/user/howdy-camera-bridge.service"
fi
	# Trailing colon: chown uses the user's login group instead of
	# assuming a group named like the user (issue #75).
	chown -R "$REAL_USER:" "$REAL_HOME/.config/systemd/user"

# Deliberately NOT enabled: pam.py starts/stops the unit on demand.
# Non-fatal like uninstall.sh: a missing/unreachable user manager (e.g.
# SSH install without a login session) must not abort mid-install after
# everything else was already applied; the unit loads on next login.
systemctl --user --machine="$REAL_USER@.host" daemon-reload 2>/dev/null || \
	echo ">> WARNING: could not reload user systemd manager; unit will load on next login" >&2

# Enrollment wrapper: `sudo howdy add` alone can't work because the PAM
# sudo stack stops the bridge before the CLI captures. This script owns
# the bridge lifetime for the duration of the enrollment.
install -Dm755 "$REPO_DIR/bridge/howdy-enroll.sh" /usr/local/bin/howdy-enroll

# --------------------------------------------------------- howdy pam module
echo ">> Installing Python-3 PAM module (backup of previous version kept)..."
# Snapshot a file before modifying it, but only while it is still pristine:
# on a re-run the target may already contain our modification, and backing
# that up would make uninstall "restore" the modified file (issue #38).
backup_if_pristine() { # <file> <marker meaning already modified>
	if [ -e "$1" ] && ! grep -q -- "$2" "$1" 2>/dev/null; then
		cp -a "$1" "$1.bak.$TS"
	fi
}

backup_if_pristine /usr/lib/security/howdy/pam.py 'BRIDGE_UNIT'
install -m644 "$REPO_DIR/howdy/pam.py" /usr/lib/security/howdy/pam.py

# compare.py: add support for a per-user override config (HOWDY_USER_CONFIG)
backup_if_pristine /usr/lib/security/howdy/compare.py 'HOWDY_USER_CONFIG'
install -m644 "$REPO_DIR/howdy/compare.py" /usr/lib/security/howdy/compare.py

# YuNet face detector (fast DNN, works on IR frames where dlib fails)
install -m644 "$REPO_DIR/howdy/yunet_detector.py" /usr/lib/security/howdy/yunet_detector.py
if [ ! -d /usr/lib/security/howdy/dlib-data ]; then
	# Howdy package layout change (no dlib-data at all): mktemp below would
	# fail and abort a half-applied install under set -e, so skip the model
	# instead, mirroring the config.ini/add.py guards (issue #50).
	echo ">> WARNING: /usr/lib/security/howdy/dlib-data missing; skipping YuNet model install" >&2
elif [ ! -f /usr/lib/security/howdy/dlib-data/yunet.onnx ]; then
	# Download to a temp file and move into place only on success: a failed
	# curl must not leave a truncated model that blocks re-download.
	YUNET_TMP=$(mktemp /usr/lib/security/howdy/dlib-data/.yunet.XXXXXX)
	if curl -fsSL "https://github.com/opencv/opencv_zoo/raw/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx" \
		-o "$YUNET_TMP" \
		&& mv "$YUNET_TMP" /usr/lib/security/howdy/dlib-data/yunet.onnx \
		&& chmod 644 /usr/lib/security/howdy/dlib-data/yunet.onnx; then
		echo ">> Downloaded YuNet face detector model"
	else
		rm -f "$YUNET_TMP"
		echo ">> WARNING: could not download yunet.onnx; falling back to dlib detectors" >&2
	fi
fi
chmod 644 /usr/lib/security/howdy/dlib-data/yunet.onnx 2>/dev/null || true

# cli/add.py: same YuNet preference for enrollment (file not vendored, patch inline)
ADD_PY=/usr/lib/security/howdy/cli/add.py
if [ -f "$ADD_PY" ] && ! grep -q yunet_detector "$ADD_PY"; then
	# Pre-validate the template before touching anything: a Howdy update that
	# changed add.py must not abort the whole install (set -e) after pam.py,
	# compare.py, yunet_detector.py, bridge and sudoers were already installed.
	if ! grep -qF 'use_cnn = config.getboolean("core", "use_cnn", fallback=False)' "$ADD_PY" \
		|| ! grep -qF 'face_locations = face_detector(gsframe, 1)' "$ADD_PY"; then
		echo ">> WARNING: add.py template changed; skipping YuNet enrollment patch" >&2
	else
	cp -a "$ADD_PY" "$ADD_PY.bak.$TS"
	if ! python3 - "$ADD_PY" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """use_cnn = config.getboolean("core", "use_cnn", fallback=False)
if use_cnn:
	face_detector = dlib.cnn_face_detection_model_v1(path + "/../dlib-data/mmod_human_face_detector.dat")
else:
	face_detector = dlib.get_frontal_face_detector()"""
new = old + """

# Prefer the fast YuNet (OpenCV DNN) detector when available: dlib HOG
# never fires on IR frames and the CNN takes 20+ s per frame.
try:
	from yunet_detector import maybe_create
	yunet = maybe_create(path + "/..")
	if yunet is not None:
		face_detector = yunet
except Exception:
	pass"""
assert old in s, "add.py template changed"
s = s.replace(old, new)
old2 = "\tface_locations = face_detector(gsframe, 1)"
new2 = """\t# YuNet wants the raw color frame (CLAHE breaks it on IR frames)
\tif getattr(face_detector, "is_color", False):
\t\tface_locations = face_detector(frame, 1)
\telse:
\t\tface_locations = face_detector(gsframe, 1)"""
assert old2 in s, "add.py detection call changed"
s = s.replace(old2, new2)
open(p, 'w').write(s)
PY
		then
			# Patch half-applied (first replace done, second assert fired):
			# put the pristine template back instead of leaving a broken file.
			cp -a "$ADD_PY.bak.$TS" "$ADD_PY"
			rm -f "$ADD_PY.bak.$TS"
			echo ">> WARNING: add.py template changed mid-patch; restored backup, skipping YuNet enrollment patch" >&2
		else
			echo ">> Patched cli/add.py for YuNet detection"
		fi
	fi
fi

# Default per-user override file (the whole point: user-settable settings
# like dark_threshold without touching root-owned files)
if [ ! -f "$REAL_HOME/.config/howdy/config.ini" ]; then
	install -d -m755 "$REAL_HOME/.config/howdy"
	install -m644 "$REPO_DIR/howdy/user-config.example.ini" \
		"$REAL_HOME/.config/howdy/config.ini"
	if [ "$CAM_MODE" = ir ]; then
		# The example ships the RGB threshold (90); the IR feed is well
		# lit by the strobe, so align the user override with the system
		# IR value so it does not shadow the IR tuning above.
		sed -i 's|^dark_threshold = .*|dark_threshold = 60|' \
			"$REAL_HOME/.config/howdy/config.ini"
	fi
	# Trailing colon: chown uses the user's login group instead of
	# assuming a group named like the user (issue #75).
	chown -R "$REAL_USER:" "$REAL_HOME/.config/howdy"
fi

# The lock screen (omarchy-shell) runs PAM as the *user*, so Howdy's
# resources must be readable by non-root. dlib encodings are not
# reversible to images.
echo ">> Loosening Howdy file permissions for user-context PAM (lock screen)..."
# A howdy package layout change must not abort the install (set -e) after
# the PAM stacks, sudoers, units and /etc configs were already written, so
# every path here is existence-checked instead of assumed (issue #43).
for _dir in cli recorders dlib-data models pam-config snapshots; do
	if [ -d "/usr/lib/security/howdy/$_dir" ]; then
		chmod 755 "/usr/lib/security/howdy/$_dir"
	fi
done
chmod 644 /usr/lib/security/howdy/config.ini /usr/lib/security/howdy/compare.py \
	/usr/lib/security/howdy/snapshot.py \
	/usr/lib/security/howdy/logo.png /usr/lib/security/howdy/recorders/*.py \
	/usr/lib/security/howdy/cli/*.py 2>/dev/null || true
chmod 644 /usr/lib/security/howdy/models/*.dat /usr/lib/security/howdy/dlib-data/*.dat 2>/dev/null || true
if [ -d /usr/lib/security/howdy/snapshots ]; then
	chmod 1777 /usr/lib/security/howdy/snapshots
fi
# cli.py must stay executable: /usr/bin/howdy is a symlink to it, and a
# non-executable target makes `sudo howdy` fail with "command not found"
if [ -e /usr/lib/security/howdy/cli.py ]; then
	chmod 755 /usr/lib/security/howdy/cli.py
else
	echo ">> WARNING: /usr/lib/security/howdy/cli.py missing; \`sudo howdy\` may need attention" >&2
fi
rm -rf /usr/lib/security/howdy/__pycache__ /usr/lib/security/howdy/cli/__pycache__ \
	/usr/lib/security/howdy/recorders/__pycache__

# Low-light handling depends on the feed: RGB frames are bright but noisy
# in dim rooms, IR strobe frames are well lit but the unilluminated
# background stays dark (~40% of pixels), so a high threshold tolerates
# that while still skipping genuinely unlit frames.
# Snapshot the pristine config before any installer seds touch it, so the
# backup can actually restore the pre-install configuration. Skip it when a
# previous install already pointed howdy at the loopback (issue #38).
# The whole tuning block is guarded: a missing config.ini (howdy package
# layout change, partial install) must not abort the install (set -e) after
# the PAM stacks, sudoers, units and bridge binaries were already applied
# (issue #45, same rationale as the issue-#43 block above).
if [ -f /usr/lib/security/howdy/config.ini ]; then
	backup_if_pristine /usr/lib/security/howdy/config.ini '^device_path = /dev/video20'
	if [ "$CAM_MODE" = ir ]; then
		sed -i 's|^dark_threshold = .*|dark_threshold = 60|' /usr/lib/security/howdy/config.ini
		# dlib encodings on noisy IR frames (5-landmark predictor) have
		# intra-person distances around 0.5; the default 3.5 (0.35) can
		# never match. 7.0 still leaves impostor distances (0.75+) out.
		sed -i 's|^certainty = .*|certainty = 7.0|' /usr/lib/security/howdy/config.ini
		# The bridge pipeline needs a few seconds to warm up after the
		# on-demand start, so give the scan more than the default 6s.
		sed -i 's|^timeout = .*|timeout = 10|' /usr/lib/security/howdy/config.ini
	else
		sed -i 's|^dark_threshold = .*|dark_threshold = 90|' /usr/lib/security/howdy/config.ini
	fi

	echo ">> Pointing howdy at the loopback device..."
	sed -i 's|^device_path = .*|device_path = /dev/video20|' /usr/lib/security/howdy/config.ini
else
	echo ">> WARNING: /usr/lib/security/howdy/config.ini missing; skipping Howdy config tuning" >&2
fi

# --------------------------------------------------------------- sudo PAM
# Both PAM stacks are existence-checked: on a missing file, grep would fail
# into the insert branch, cp -a would abort under set -e, and the heredoc
# would create a PAM file with the face-auth line but no password fallback,
# locking out password sudo (issue #45, same rationale as issue #43).
echo ">> Wiring Howdy into /etc/pam.d/sudo (face first, password fallback)..."
LINE='auth\t\tsufficient\tpam_python3.so /usr/lib/security/howdy/pam.py'
if [ ! -f /etc/pam.d/sudo ]; then
	echo ">> WARNING: /etc/pam.d/sudo missing; skipping Howdy PAM wiring" >&2
elif ! grep -q 'howdy/pam.py' /etc/pam.d/sudo; then
	cp -a /etc/pam.d/sudo "/etc/pam.d/sudo.bak.$TS"
	# The rewrite is atomic (temp file + os.replace) and a failure of the
	# whole step is non-fatal: write_text truncates in place, so a failure
	# mid-write could otherwise leave a broken sudo PAM stack that locks
	# out password sudo (issue #56). With os.replace, a failure leaves the
	# original file untouched, so we only warn.
	if ! python3 - "$LINE" <<'PY'
import os
import stat
import sys
import tempfile
from pathlib import Path
line = sys.argv[1].replace('\\t', '\t')
p = Path('/etc/pam.d/sudo')
text = p.read_text()
if text.startswith('#%PAM-1.0'):
    parts = text.split('\n', 1)
    # split() strips the delimiter, so rejoin it or the inserted line
    # ends up concatenated with the first real directive.
    new = parts[0] + '\n' + line + '\n' + parts[1] if len(parts) > 1 else parts[0] + '\n' + line
else:
    new = line + '\n' + text
fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix='.pam.')
try:
    with os.fdopen(fd, 'w') as f:
        f.write(new)
    # Preserve the original file's mode and ownership over the swap
    st = os.stat(str(p))
    os.chmod(tmp, stat.S_IMODE(st.st_mode))
    os.chown(tmp, st.st_uid, st.st_gid)
    os.replace(tmp, str(p))
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
	then
		echo ">> WARNING: could not rewrite /etc/pam.d/sudo; continuing without face auth (password still works)" >&2
	fi
fi

# --------------------------------------------------------------- lock screen
echo ">> Wiring Howdy into /etc/pam.d/omarchy-lock-password (screen unlock)..."
LOCK_LINE='auth       sufficient                  pam_python3.so /usr/lib/security/howdy/pam.py'
if [ ! -f /etc/pam.d/omarchy-lock-password ]; then
	echo ">> WARNING: /etc/pam.d/omarchy-lock-password missing; skipping Howdy PAM wiring" >&2
elif ! grep -q 'howdy/pam.py' /etc/pam.d/omarchy-lock-password; then
	cp -a /etc/pam.d/omarchy-lock-password "/etc/pam.d/omarchy-lock-password.bak.$TS"
	# Same atomic, non-fatal rewrite as the sudo stack above (issue #56).
	if ! python3 - "$LOCK_LINE" <<'PY'
import os
import stat
import sys
import tempfile
from pathlib import Path
line = sys.argv[1].replace('\\t', '\t')
p = Path('/etc/pam.d/omarchy-lock-password')
text = p.read_text()
if text.startswith('#%PAM-1.0'):
    parts = text.split('\n', 1)
    # split() strips the delimiter, so rejoin it or the inserted line
    # ends up concatenated with the first real directive.
    new = parts[0] + '\n' + line + '\n' + parts[1] if len(parts) > 1 else parts[0] + '\n' + line
else:
    new = line + '\n' + text
fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix='.pam.')
try:
    with os.fdopen(fd, 'w') as f:
        f.write(new)
    # Preserve the original file's mode and ownership over the swap
    st = os.stat(str(p))
    os.chmod(tmp, stat.S_IMODE(st.st_mode))
    os.chown(tmp, st.st_uid, st.st_gid)
    os.replace(tmp, str(p))
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
	then
		echo ">> WARNING: could not rewrite /etc/pam.d/omarchy-lock-password; continuing without face auth (password still works)" >&2
	fi
fi

cat <<'EOF'

=======================================================================
Installed. Next steps:

  1. Enroll your face - see the mode-specific NOTE below
     (IR: sudo howdy-enroll; RGB: sudo howdy add). Repeat 2-3x.

  2. Test:
        sudo -k && sudo -v
        Lock the screen (omarchy system lock) and unlock with your face.

  3. Recovery (if anything breaks, as root):
        cp -a /etc/pam.d/sudo.bak.* /etc/pam.d/sudo   # newest backup
        cp -a /etc/pam.d/omarchy-lock-password.bak.* /etc/pam.d/omarchy-lock-password

The camera is started only for the duration of each face check and
stopped right after - it is not running in the background.
=======================================================================
EOF

if [ "$CAM_MODE" = ir ]; then
	cat <<'EOF'

NOTE (IR mode):
  - Do NOT use plain `sudo howdy add` - the PAM sudo stack stops the
    camera bridge before the CLI can capture. Use the wrapper instead:
        sudo howdy-enroll        # repeat 2-3x, varied distance
  - RGB models may match poorly on IR frames: re-enroll fresh models
    for IR (sudo howdy clear, then sudo howdy-enroll).
EOF
fi

cat <<'EOF'

NOTE:
  - If your session predates the install, the video-group membership
    added above needs a re-login to take effect (the loopback device is
    0660 root:video).
EOF
