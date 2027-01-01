#!/bin/sh
# Root enrollment helper: wraps `howdy add` with the camera bridge lifetime.
#
# Plain `sudo howdy add` cannot work on its own: the PAM sudo stack starts
# the bridge for the password/face prompt and stops it right after, so
# howdy's CLI then finds /dev/video20 idle. This wrapper runs the bridge
# only for the duration of the enrollment.
set -eu

# Same no-UID-1000-guess rule as install.sh/uninstall.sh (issue #79).
REAL_USER="${SUDO_USER:-${TARGET_USER:-}}"
[ -n "$REAL_USER" ] || {
	echo "Cannot determine target user." >&2
	echo "Run via sudo (so SUDO_USER is set), or pass TARGET_USER=<username>." >&2
	exit 1
}

MACHINE=--machine="$REAL_USER@.host"
cleanup() {
	systemctl --user "$MACHINE" stop howdy-camera-bridge.service 2>/dev/null || true
}
trap cleanup EXIT INT TERM

systemctl --user "$MACHINE" start howdy-camera-bridge.service

# Bridge needs ~1.5s (libcamera warmup) before the first usable frames
sleep 2

howdy add "$@"
