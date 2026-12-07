#!/bin/sh
#
# Launcher used by the KOReader plugin on Kobo devices.

KINAMP_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

export LD_LIBRARY_PATH="$KINAMP_DIR/libs_kobo${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# MediaTek-based Kobos (e.g. Libra Colour 2024) ship mtkbtmwrpcaudiosink
# instead of PulseAudio's pulsesink. Auto-select it unless overridden.
if [ -z "$KINAMP_SINK" ] && command -v gst-inspect-1.0 >/dev/null 2>&1; then
    if ! gst-inspect-1.0 pulsesink >/dev/null 2>&1 && gst-inspect-1.0 mtkbtmwrpcaudiosink >/dev/null 2>&1; then
        export KINAMP_SINK="audioconvert ! audioresample ! mtkbtmwrpcaudiosink"
    fi
fi

KINAMPMIN="KinAMP-minimal"
KINAMP_RUNTIME_DIR="${KINAMP_RUNTIME_DIR:-/tmp}"
STATUS_FILE="$KINAMP_RUNTIME_DIR/kinamp_status"
CMD_FIFO="$KINAMP_RUNTIME_DIR/kinamp_cmd"

background_pid() {
    if [ -f "$STATUS_FILE" ]; then
        pid=$(sed -n 's/^pid=//p' "$STATUS_FILE" | head -n 1)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            echo "$pid"
            return 0
        fi
    fi
    pgrep -x "$(printf '%s' "$KINAMPMIN" | cut -c1-15)" 2>/dev/null | head -n 1
}

pid=$(background_pid)
if [ -n "$pid" ]; then
    kill "$pid" 2>/dev/null
    i=0
    while [ $i -lt 3 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null
        rm -f "$STATUS_FILE" "$CMD_FIFO"
    fi
fi

cd "$KINAMP_DIR"
./$KINAMPMIN --daemon "$@"
