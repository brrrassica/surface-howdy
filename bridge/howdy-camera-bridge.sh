#!/bin/sh
# Howdy camera bridge: feeds the IPU3 front camera (via libcamera) into a
# v4l2loopback device that Howdy can read.
#
# v4l2loopback does not rotate the image; if the upside-down mounted sensor
# needs a 180-degree flip it has to be done in userspace (videoflip after
# videoconvert), not via a nonexistent module parameter.
#
# Camera identity and device are configured in /etc/howdy-camera-bridge.conf

CONF="${CONF:-/etc/howdy-camera-bridge.conf}"
[ -f "$CONF" ] && . "$CONF"

DEVICE="${DEVICE:-/dev/video20}"
: "${CAMERA_NAME:?CAMERA_NAME not set in $CONF}"

exec gst-launch-1.0 libcamerasrc camera-name="$CAMERA_NAME" ! videoconvert ! v4l2sink device="$DEVICE" sync=false
