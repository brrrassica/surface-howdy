#!/bin/sh
# IR camera bridge (runs as your user, on demand via PAM):
#  1. asks the root helper to enable the ov7251 raw path (sudoers rule
#     limits NOPASSWD to that one script)
#  2. streams the CIO2 capture node (ip3y 10-bit) via v4l2-ctl mmap
#     capture into a FIFO; howdy-camera-ir-stream.py unpacks it to GREY and
#     writes the v4l2loopback device (/dev/video20) that Howdy reads
#  3. disables the sensor link again on exit so the camera is fully off
#     between authentications
set -u

SETUP=/usr/local/bin/howdy-camera-ir-setup.sh
STREAM=/usr/local/bin/howdy-camera-ir-stream.py
CAP=/dev/video12
LOOP=/dev/video20
# V4L2 node indices are not stable across boots (probe order, kernel
# version, module load order). Prefer the CIO2 capture node that the media
# topology reports for the ov7251 path (same discovery as the root setup
# helper); keep the default if discovery fails.
for _m in /dev/media*; do
	[ -c "$_m" ] || continue
	media-ctl -d "$_m" -p 2>/dev/null | grep -q ov7251 || continue
	_node=$(media-ctl -d "$_m" -p 2>/dev/null | awk '
		/^- entity/ { e = $0 }
		/device node name/ && e ~ /ipu3-cio2 2/ { print $NF; exit }')
	[ -n "$_node" ] && { CAP=$_node; break; }
done
LOG_DIR="${XDG_RUNTIME_DIR:-${HOME}/.cache}"
LOG="$LOG_DIR/howdy-bridge.log"
mkdir -p "$LOG_DIR"
# Refuse to write through a pre-created symlink in a shared location.
[ -L "$LOG" ] && rm -f "$LOG"

# Initialize before installing the trap so cleanup never dereferences
# unset variables under set -u on an early exit/signal.
FIFO_DIR=""
FIFO=""
UNPACKED=""
PRODUCER=""
UNPACKER=""
SINK=""
CLEANED=0

cleanup() {
	# TERM and EXIT both fire on a stop; only unwind once.
	[ "$CLEANED" = 1 ] && return 0
	CLEANED=1
	# Kill every pipeline stage (not just the producer) before asking the
	# setup helper to power the sensor down: with KillMode=process the unit
	# only signals this script, so the children are ours to stop, and `off`
	# must not race a still-open capture stream (issue #40).
	for _pid in "$PRODUCER" "$UNPACKER" "$SINK"; do
		[ -n "$_pid" ] && kill "$_pid" 2>/dev/null
	done
	for _pid in "$PRODUCER" "$UNPACKER" "$SINK"; do
		[ -n "$_pid" ] && wait "$_pid" 2>/dev/null
	done
	# Only remove FIFOs/dir we actually created.
	[ -n "$FIFO" ] && rm -f "$FIFO"
	[ -n "$UNPACKED" ] && rm -f "$UNPACKED"
	[ -n "$FIFO_DIR" ] && rmdir "$FIFO_DIR" 2>/dev/null
	# Always try to disable the IR sensor link/strobe, even if setup only
	# partially applied before a failure; `off` is best-effort.
	sudo -n "$SETUP" off 2>/dev/null
	echo "bridge: cleaned up $$ $(date +%T)" >> "$LOG"
}
# Install the trap before any stateful setup runs so a failure between
# `setup on` and here cannot leave the camera powered on.
trap cleanup EXIT INT TERM

# Setup can transiently fail (EBUSY while a previous run's cleanup
# still holds the device): retry a few times before giving up. Each
# attempt may partially enable hardware; cleanup unwinds with `off`.
ok=0
for _ in 1 2 3 4 5; do
	if sudo -n "$SETUP" on; then
		ok=1
		break
	fi
	sleep 1
done
if [ "$ok" != 1 ]; then
	echo "bridge: setup on failed" >> "$LOG"
	# Unwind any partially-applied setup explicitly; cleanup will
	# also run `off` on exit. `off` is best-effort.
	sudo -n "$SETUP" off 2>/dev/null
	exit 1
fi
echo "bridge: started $$ $(date +%T)" >> "$LOG"

# Private FIFO directory: mktemp -d is atomic and 0700, unlike `mktemp -u`
# in world-writable /tmp, where another user could win the race and receive
# the raw IR frames (issue #42).
FIFO_DIR=$(mktemp -d "$LOG_DIR/howdy-ir.XXXXXX") || {
	echo "bridge: cannot create runtime dir in $LOG_DIR" >> "$LOG"
	exit 1
}
FIFO="$FIFO_DIR/raw.fifo"
UNPACKED="$FIFO_DIR/grey.fifo"
mkfifo -m 600 "$FIFO" "$UNPACKED" || {
	echo "bridge: cannot create FIFOs in $FIFO_DIR" >> "$LOG"
	exit 1
}

# Producer: mmap capture from the CIO2 node (it has no read() support),
# endless stream into the FIFO until killed.
v4l2-ctl -d "$CAP" --stream-mmap --stream-skip=3 \
	--stream-count=1000000000 --stream-to="$FIFO" &
PRODUCER=$!

# Unpacker (Y10 -> GREY) and ffmpeg (proper V4L2 OUTPUT into the loopback)
# run as separate, individually tracked processes so cleanup can stop both.
"$STREAM" "$FIFO" > "$UNPACKED" &
UNPACKER=$!
ffmpeg -hide_banner -loglevel error \
	-f rawvideo -pixel_format nv12 -video_size 640x480 -framerate 30 \
	-i "$UNPACKED" -f v4l2 "$LOOP" &
SINK=$!

wait "$SINK"
