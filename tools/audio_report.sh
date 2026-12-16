#!/bin/sh
# SPDX-License-Identifier: MIT
# audio_report.sh: one read-only snapshot of everything HDMI/DP audio on this GPU, written to ~/gpu/audio-report.txt (and printed).
# Changes nothing. Run after the 4K120 mode is up, optionally after `sudo sysctl debug.phxfrl_audio=1`.
OUT="$HOME/gpu/audio-report.txt"
mkdir -p "$HOME/gpu"
{
echo "== date"; date
echo "== macOS"; sw_vers
echo "== boot-args"; nvram boot-args 2>/dev/null
echo "== audio PCI functions on a 1002 vendor (device-id is little-endian: ab30 shows as 30ab0000)"
ioreg -r -c IOPCIDevice -l 2>/dev/null | grep -E '"(vendor-id|device-id|IOName|class-code)"|\+-o ' | grep -B3 -A1 -E 'HDAU|0004|"IOName" = "(HDAU|pci1002,ab)' | head -60
echo "== kexts"; kextstat 2>/dev/null | grep -i -E 'vermilion|phx|AppleGFXHDA|Lilu|AppleHDA'
echo "== sysctl debug.phx*audio* / frl"
sysctl -a 2>/dev/null | grep -E 'debug\.phxaudio|debug\.phxfrl'
echo "== audio devices (system_profiler)"; system_profiler SPAudioDataType 2>/dev/null | head -60
echo "== PhxAMDFB audio-related properties"
ioreg -r -c PhxAMDFB -l 2>/dev/null | grep -i -E 'audio|connector-type|av-signal|phx-head|edid' | head -30
echo "== AppleGFXHDA objects"; ioreg -l 2>/dev/null | grep -i -E 'AppleGFXHDA|HDAU' | head -30
echo "== recent kernel log: audio / FRL"
log show --last 15m --predicate 'sender == "kernel"' 2>/dev/null | grep -i -E 'phxaudio|VermilionAudio|AppleGFXHDA|phxfrl_audio|debug.phxfrl' | tail -40
} > "$OUT" 2>&1
cat "$OUT"
echo; echo "saved to $OUT"
