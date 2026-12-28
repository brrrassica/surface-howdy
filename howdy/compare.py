# Compare incomming video with known faces
# Running in a local python instance to get around PATH issues

# Import time so we can start timing asap
import time

# Start timing
timings = {
	"st": time.time()
}

# Import required modules
import sys
import os
import json
import configparser
import pwd
import dlib
import cv2
import datetime
import snapshot
import numpy as np
import _thread as thread
from recorders.video_capture import VideoCapture


def init_detector(lock):
	"""Start face detector, encoder and predictor in a new thread"""
	global face_detector, pose_predictor, face_encoder, init_error

	# Any failure in the sequence below (corrupt model file, missing CNN
	# model with use_cnn on, dlib constructor throwing) must still release
	# the lock, or the main thread blocks forever at lock.acquire() and
	# every sudo hangs (issue #59). sys.exit only kills this thread, so
	# the main thread checks init_error afterwards and exits nonzero.
	init_ok = False
	try:
		# Test if at lest 1 of the data files is there and abort if it's not
		if not os.path.isfile(PATH + "/dlib-data/shape_predictor_5_face_landmarks.dat"):
			print("Data files have not been downloaded, please run the following commands:")
			print("\n\tcd " + PATH + "/dlib-data")
			print("\tsudo ./install.sh\n")
			sys.exit(1)

		# Use the CNN detector if enabled
		if use_cnn:
			face_detector = dlib.cnn_face_detection_model_v1(PATH + "/dlib-data/mmod_human_face_detector.dat")
		else:
			face_detector = dlib.get_frontal_face_detector()

		# Prefer the fast YuNet (OpenCV DNN) detector when its model is
		# available: dlib HOG never fires on IR frames and the CNN takes
		# 20+ s per frame on this hardware.
		try:
			from yunet_detector import maybe_create
			yunet = maybe_create(PATH)
			if yunet is not None:
				face_detector = yunet
		except Exception:
			pass

		# Start the others regardless
		pose_predictor = dlib.shape_predictor(PATH + "/dlib-data/shape_predictor_5_face_landmarks.dat")
		face_encoder = dlib.face_recognition_model_v1(PATH + "/dlib-data/dlib_face_recognition_resnet_model_v1.dat")

		# Note the time it took to initialize detectors
		timings["ll"] = time.time() - timings["ll"]
		init_ok = True
	finally:
		if not init_ok:
			init_error = True
		lock.release()


def make_snapshot(type):
	"""Generate snapshot after detection"""
	snapshot.generate(snapframes, [
		type + " LOGIN",
		"Date: " + datetime.datetime.now(datetime.timezone.utc).strftime("%Y/%m/%d %H:%M:%S UTC"),
		"Scan time: " + str(round(time.time() - timings["fr"], 2)) + "s",
		"Frames: " + str(frames) + " (" + str(round(frames / (time.time() - timings["fr"]), 2)) + "FPS)",
		"Hostname: " + os.uname().nodename,
		"Best certainty value: " + str(round(lowest_certainty * 10, 1))
	])


# Make sure we were given an username to tast against
if len(sys.argv) < 2:
	sys.exit(12)

# Get the absolute path to the current directory
PATH = os.path.abspath(__file__ + "/..")

# The username of the user being authenticated
user = sys.argv[1]
# The model file contents
models = []
# Encoded face models
encodings = []
# Parallel to `encodings`: the index of the model each encoding came from,
# so a winner in the flattened list reports its real model (issue #53)
encoding_model_index = []
# Amount of ignored 100% black frames
black_tries = 0
# Amount of ingnored dark frames
dark_tries = 0
# Total amount of frames captured
frames = 0
# Captured frames for snapshot capture
snapframes = []
# Tracks the lowest certainty value in the loop
lowest_certainty = 10
# Face recognition/detection instances
face_detector = None
pose_predictor = None
face_encoder = None
# Set by init_detector when the init sequence failed; the main thread
# exits nonzero instead of scanning with a half-initialized detector
init_error = False

# Try to load the face model from the models folder
try:
	with open(PATH + "/models/" + user + ".dat") as model_file:
		models = json.load(model_file)

	for i, model in enumerate(models):
		encodings += model["data"]
		encoding_model_index += [i] * len(model["data"])
except FileNotFoundError:
	sys.exit(10)
except Exception as err:
	print("Invalid face model for user {}: {}".format(user, err))
	sys.exit(14)

# Check if the file contains a model
if len(models) < 1:
	sys.exit(10)

# A model entry can parse but hold an empty "data" list (failed or
# interrupted `howdy add`, hand-edited file). That passes the len(models)
# check but leaves `encodings` empty, so the first match below would
# raise instead of reporting a clean status (issue #72)
if not encodings:
	sys.exit(14)

# Read config from disk
config = configparser.ConfigParser()
config.read(PATH + "/config.ini")
# Per-user override (e.g. low-light dark_threshold), set by the PAM module
# to the authenticating user's ~/.config/howdy/config.ini.
# Only allow a small set of safe keys to prevent weakening authentication.
_user_cfg = os.environ.get("HOWDY_USER_CONFIG")
if _user_cfg:
	# Keys a user config may override, with (min, max) bounds so an entry
	# can't disable the scan or make matching vacuous (issue #62). Keys are
	# matched case-insensitively as (section, option).
	SAFE_USER_CONFIG_KEYS = {
		("video", "dark_threshold"): (1.0, 100.0),
		("video", "certainty"): (1.0, 10.0),
		("video", "timeout"): (1.0, 60.0),
	}
	if os.path.islink(_user_cfg):
		print("Ignoring user config {}: user config is a symlink".format(_user_cfg))
	elif os.path.isfile(_user_cfg):
		try:
			st = os.stat(_user_cfg)
			allowed_uids = {0}
			try:
				allowed_uids.add(pwd.getpwnam(user).pw_uid)
			except KeyError:
				pass
			if st.st_uid not in allowed_uids:
				raise ValueError("user config has unsafe owner")

			user_config = configparser.ConfigParser()
			user_config.read(_user_cfg)
			for section in user_config.sections():
				section_l = section.lower()
				for key, value in user_config.items(section):
					bounds = SAFE_USER_CONFIG_KEYS.get((section_l, key.lower()))
					if bounds is None:
						continue
					# Numeric keys are range-checked: an invalid or
					# out-of-bounds value is skipped with a warning
					# instead of silently applied
					try:
						num = float(value)
					except ValueError:
						print("Ignoring user config [{}] {}: not a number ({})".format(section_l, key, value))
						continue
					if not bounds[0] <= num <= bounds[1]:
						print("Ignoring user config [{}] {} = {}: out of range [{}, {}]".format(section_l, key, value, bounds[0], bounds[1]))
						continue
					if not config.has_section(section_l):
						config.add_section(section_l)
					config.set(section_l, key, value)
		except Exception as err:
			print("Ignoring user config {}: {}".format(_user_cfg, err))

# Get all config values needed
use_cnn = config.getboolean("core", "use_cnn", fallback=False)
timeout = config.getint("video", "timeout", fallback=5)
dark_threshold = config.getfloat("video", "dark_threshold", fallback=50.0)
video_certainty = config.getfloat("video", "certainty", fallback=3.5) / 10
end_report = config.getboolean("debug", "end_report", fallback=False)
capture_failed = config.getboolean("snapshots", "capture_failed", fallback=False)
capture_successful = config.getboolean("snapshots", "capture_successful", fallback=False)

# Save the time needed to start the script
timings["in"] = time.time() - timings["st"]

# Import face recognition, takes some time
timings["ll"] = time.time()

# Start threading and wait for init to finish
lock = thread.allocate_lock()
lock.acquire()
thread.start_new_thread(init_detector, (lock, ))

# Start video capture on the IR camera
timings["ic"] = time.time()

video_capture = VideoCapture(config)

# Read exposure from config to use in the main loop
exposure = config.getint("video", "exposure", fallback=-1)

# Note the time it took to open the camera
timings["ic"] = time.time() - timings["ic"]

# wait for thread to finish
lock.acquire()
lock.release()
del lock
if init_error:
	# sys.exit in the worker thread only killed that thread; a failed
	# detector init (missing/corrupt model files) must fail the whole
	# process instead of scanning with no detector (issue #59)
	sys.exit(12)

# Fetch the max frame height
max_height = config.getfloat("video", "max_height", fallback=0.0)
# Get the height of the image
height = video_capture.internal.get(cv2.CAP_PROP_FRAME_HEIGHT) or 1

# Calculate the amount the image has to shrink
scaling_factor = (max_height / height) or 1

# Start the read loop (timeout, dark_threshold and end_report were already
# read with fallbacks above; do not re-read without fallbacks here)
frames = 0
valid_frames = 0
timings["fr"] = time.time()
dark_running_total = 0

clahe = cv2.createCLAHE(clipLimit=2.0, tileGridSize=(8, 8))

while True:
	# Increment the frame count every loop
	frames += 1

	# Stop if we've exceded the time limit
	if time.time() - timings["fr"] > timeout:
		# Create a timeout snapshot if enabled
		if capture_failed:
			make_snapshot("FAILED")

		if valid_frames == 0:
			# black frames are skipped before the darkness counters are
			# touched, so with an all-black stream "dark_tries ==
			# valid_frames" is vacuously true (0 == 0) and the old code
			# blamed dark_threshold. A dead/miswired stream is a different
			# failure: report it separately (issue #54).
			print("Camera produced only black frames (%d black of %d frames); check the camera bridge/stream, not dark_threshold" % (black_tries, frames))
			sys.exit(15)
		elif dark_tries == valid_frames:
			print("All frames were too dark, please check dark_threshold in config")
			print("Average darkness: " + str(dark_running_total / max(1, valid_frames)) + ", Threshold: " + str(dark_threshold))
			sys.exit(13)
		else:
			sys.exit(11)

	# Grab a single frame of video
	frame, gsframe = video_capture.read_frame()
	gsframe = clahe.apply(gsframe)

	# If snapshots have been turned on
	if capture_failed or capture_successful:
		# Start capturing frames for the snapshot
		if len(snapframes) < 3:
			snapframes.append(frame)

	# Create a histogram of the image with 8 values
	hist = cv2.calcHist([gsframe], [0], None, [8], [0, 256])
	# All values combined for percentage calculation
	hist_total = np.sum(hist)

	# Calculate frame darkness
	darkness = (hist[0] / hist_total * 100)

	# If the image is fully black due to a bad camera read,
	# skip to the next frame
	if (hist_total == 0) or (darkness == 100):
		black_tries += 1
		continue

	dark_running_total += darkness
	valid_frames += 1
	# If the image exceeds darkness threshold due to subject distance,
	# skip to the next frame
	if (darkness > dark_threshold):
		dark_tries += 1
		continue

	# If the hight is too high
	if scaling_factor != 1:
		# Apply that factor to the frame
		frame = cv2.resize(frame, None, fx=scaling_factor, fy=scaling_factor, interpolation=cv2.INTER_AREA)
		gsframe = cv2.resize(gsframe, None, fx=scaling_factor, fy=scaling_factor, interpolation=cv2.INTER_AREA)

	# Get all faces from that frame as encodings
	# Upsamples 1 time
	# YuNet wants the raw color frame (CLAHE breaks it on IR frames)
	if getattr(face_detector, "is_color", False):
		face_locations = face_detector(frame, 1)
	else:
		face_locations = face_detector(gsframe, 1)

	# Loop through each face
	for fl in face_locations:
		# CNN mmod detections wrap the rectangle in .rect; YuNet/HOG return dlib.rectangle directly
		if hasattr(fl, "rect"):
			fl = fl.rect

		# Fetch the faces in the image
		face_landmark = pose_predictor(frame, fl)
		face_encoding = np.array(face_encoder.compute_face_descriptor(frame, face_landmark, 1))

		# Match this found face against a known face
		matches = np.linalg.norm(encodings - face_encoding, axis=1)

		# Get best match
		match_index = np.argmin(matches)
		match = matches[match_index]

		# Update certainty if we have a new low
		if lowest_certainty > match:
			lowest_certainty = match

		# Check if a match that's confident enough
		if 0 < match < video_certainty:
			timings["tt"] = time.time() - timings["st"]
			timings["fl"] = time.time() - timings["fr"]

			# If set to true in the config, print debug text
			if end_report:
				def print_timing(label, k):
					"""Helper function to print a timing from the list"""
					print("  %s: %dms" % (label, round(timings[k] * 1000)))

				# Print a nice timing report
				print("Time spent")
				print_timing("Starting up", "in")
				print("  Open cam + load libs: %dms" % (round(max(timings["ll"], timings["ic"]) * 1000, )))
				print_timing("  Opening the camera", "ic")
				print_timing("  Importing recognition libs", "ll")
				print_timing("Searching for known face", "fl")
				print_timing("Total time", "tt")

				print("\nResolution")
				width = video_capture.fw or 1
				print("  Native: %dx%d" % (height, width))
				# Save the new size for diagnostics
				scale_height, scale_width = frame.shape[:2]
				print("  Used: %dx%d" % (scale_height, scale_width))

				# Show the total number of frames and calculate the FPS by deviding it by the total scan time
				print("\nFrames searched: %d (%.2f fps)" % (frames, frames / timings["fl"]))
				print("Black frames ignored: %d " % (black_tries, ))
				print("Dark frames ignored: %d " % (dark_tries, ))
				print("Certainty of winning frame: %.3f" % (match * 10, ))

				# match_index points into the concatenated `encodings`
				# list, so map it back to the model that owns the winning
				# encoding before labelling (issue #53)
				winning_model = encoding_model_index[match_index]
				print("Winning model: %d (\"%s\")" % (winning_model, models[winning_model]["label"]))

			# Make snapshot if enabled
			if capture_successful:
				make_snapshot("SUCCESSFUL")

			# End peacefully
			sys.exit(0)

	if exposure != -1:
		# For a strange reason on some cameras (e.g. Lenoxo X1E)
		# setting manual exposure works only after a couple frames
		# are captured and even after a delay it does not
		# always work. Setting exposure at every frame is
		# reliable though.
		video_capture.internal.set(cv2.CAP_PROP_AUTO_EXPOSURE, 1.0)  # 1 = Manual
		video_capture.internal.set(cv2.CAP_PROP_EXPOSURE, float(exposure))
