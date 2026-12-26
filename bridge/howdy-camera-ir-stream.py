#!/usr/bin/env python3
# IR camera bridge unpacker (runs as your user):
# reads IPU3-packed 10-bit greyscale frames (V4L2_PIX_FMT_IPU3_Y10, 'ip3y')
# from argv[1] and writes 8-bit NV12 frames (640x480, neutral chroma) to
# stdout, for ffmpeg to push into the v4l2loopback device (/dev/video20):
#
#   ir-stream.py FIFO | ffmpeg -f rawvideo -pixel_format nv12 \
#       -video_size 640x480 -framerate 30 -i pipe:0 -f v4l2 /dev/video20
#
# Frame layout (source): 480 rows x 832 bytes; each row is 26 groups of
# 32 bytes; each group holds 25 pixels x 10 bits (LSB-first) + 6 pad bits.
import os
import signal
import sys

import numpy as np

W, H = 640, 480
# The CIO2 pads rows: 640 px at 10 bits = 800 bytes of payload, but the
# driver's bytes-per-line is 832 (800 rounded up to the next multiple of
# 64+... measured from --get-fmt-video); frames are 832 * 480 = 399360.
STRIDE = 832
FRAME = STRIDE * H                             # 399360


def unpack(frame):
	arr = np.frombuffer(frame, np.uint8).reshape(H, STRIDE)
	ng = STRIDE // 32
	bits = np.unpackbits(arr, bitorder='little').reshape(H, ng, 256)
	bits = bits[:, :, :250].reshape(H, ng * 25, 10)[:, :W]
	# Reconstruct 10-bit values, then scale to the 8-bit range (>> 2):
	# a plain uint8 cast would keep the low bits and make values wrap
	# (mid-grey 512 -> black) whenever exposure shifts a pixel past 255.
	y = ((bits * (1 << np.arange(10, dtype=np.uint16))).sum(axis=2)
		>> 2).astype(np.uint8)
	# NV12: Y plane followed by interleaved U/V; neutral chroma (0x80)
	uv = np.full(W * H // 2, 128, np.uint8)
	return y.tobytes() + uv.tobytes()


def _terminate(_signum, _frame):
	# The bridge stops this stage with SIGTERM on teardown; convert it to
	# a normal exit so __main__'s guarded flush runs instead of the
	# process dying mid-write with buffered output dropped or a
	# BrokenPipeError surfacing at interpreter finalization (issue #68).
	raise SystemExit(0)


def main(cap_path):
	vid = open(cap_path, 'rb', buffering=0)
	out = sys.stdout.buffer
	while True:
		data = b''
		while len(data) < FRAME:
			chunk = vid.read(FRAME - len(data))
			if not chunk:
				return
			data += chunk
		out.write(unpack(data))


if __name__ == '__main__':
	if len(sys.argv) != 2:
		print('usage: ir-stream.py <raw-frame-source>', file=sys.stderr)
		sys.exit(1)
	signal.signal(signal.SIGTERM, _terminate)
	try:
		main(sys.argv[1])
	except (BrokenPipeError, KeyboardInterrupt):
		pass
	finally:
		# Drain pending output on every exit path; if the consumer is gone,
		# aim stdout at devnull (the runpy trick) so the interpreter-
		# finalization flush of the still-buffered data cannot raise a
		# stray BrokenPipeError after we already handled it (issue #68).
		try:
			sys.stdout.buffer.flush()
		except (BrokenPipeError, ValueError):
			os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
