#!/bin/bash
# SPDX-License-Identifier: MIT
# HDMI audio at 4K120, started by itself at boot (LaunchDaemon local.phxaudio, from local.phxaudio.plist.in). It waits
# for the display driver, adds the audio personality (audio_match.sh on), waits until the 4K120 FRL stream is up, then
# sends the audio plan with debug.phxfrl_audio=1. Log: $PHX_ROOT/phxaudio.log. Nothing is done when $PHX_ROOT/phxaudio-off
# exists (kill switch). PHX_ROOT = the desktop user's ~/gpu. PHX_CODECINFO = head 0's audio-codec-info for audio_match.sh
# (0x090100 on the XTX machine's 7800 XT; the script's own default is 0x050100).
# Never send audio events by hand (debug.phxaudio_event, debug.phxaudio_codecinfo) and leave the TV's HDMI audio
# settings alone at 4K120. Bash 3.2.
G=${PHX_ROOT:?PHX_ROOT is the install dir, the desktop users ~/gpu}
L=$G/phxaudio.log; exec >>"$L" 2>&1
echo "== phxaudio $(date)"
[ -e "$G/phxaudio-off" ] && { echo "kill switch $G/phxaudio-off: nothing done"; exit 0; }
i=0; while [ $i -lt 90 ]; do /usr/sbin/ioreg -r -c PhxAMDFB -d1 2>/dev/null | grep -q PhxAMDFB && break; sleep 2; i=$((i+1)); done
echo "PhxAMDFB after $((i*2)) s"; sleep 20
CODECINFO=${PHX_CODECINFO:-0x090100} /bin/sh "$G/audio_match.sh" on
i=0; while [ $i -lt 120 ]; do /usr/sbin/sysctl -n debug.phxfrl_stat 2>/dev/null | grep -Eq "mode=[467] rc=0" && break; sleep 2; i=$((i+1)); done
if [ $i -lt 120 ]; then sleep 3; /usr/sbin/sysctl -w debug.phxfrl_audio=1; /usr/sbin/sysctl -n debug.phxfrl_audio_stat
else echo "no 4K120 FRL stream within 4 min: audio plan not sent"; fi
