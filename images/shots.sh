#!/bin/bash
# Take the README's screenshots from the video, so both always show the same picture.
# Usage: images/shots.sh <video.mp4>. After a new cut of the video, correct the times below and run it again.
set -euo pipefail
VIDEO=$1; OUT=$(cd "$(dirname "$0")" && pwd)

shot() { # shot <seconds> <name>: crop off the progress bar and the captions
  ffmpeg -v error -y -ss "$1" -i "$VIDEO" -frames:v 1 -vf "crop=1080:1360:0:120,scale=720:-1" "$OUT/$2.png"
}

shot 21    1-setup
shot 39    2-problem
shot 49.6  3-question
shot 58    4a-position
shot 76.5  4b-fix
shot 91.8  4c-reads
shot 106   5-cap
shot 125.4 6-choice
shot 137   7-recap
