#!/bin/sh
# Builds every package variant (all models x MyCloud OS 3 and 5) inside the
# wdpksrc build container. Run from anywhere:   sh build.sh
# Result: dist/<package>_OS3.bin / dist/<package>_OS5.bin for each model.
#
# Optional environment:
#   CONTAINER=podman      container runtime (default: docker, else podman)
#   IMAGE=wdpk/wdpk       build image (needs OpenSSL 1.x, see README)
#   MODELS="..."          override the model list
#   OS_VERSIONS="5"       build only some OS versions (default "3 5")

cd "$(dirname "$0")" || exit 1

RUNTIME="${CONTAINER:-$(command -v docker || command -v podman)}"
IMAGE="${IMAGE:-wdpk/wdpk}"
OS_VERSIONS="${OS_VERSIONS:-3 5}"
MODELS="${MODELS:-WDMyCloudEX4 WDMyCloudEX2 WDCloud WDMyCloudMirror WDMyCloud WDMyCloudEX4100 WDMyCloudDL4100 WDMyCloudEX2100 WDMyCloudDL2100 WDMyCloudMirrorGen2 MyCloudEX2Ultra MyCloudPR4100 MyCloudPR2100}"

[ -n "$RUNTIME" ] || { echo "Neither docker nor podman found."; exit 1; }

# Windows line endings make the scripts fail on the NAS ("syntax error: unexpected word").
CR=$(printf '\r')
if grep -l "$CR" Tailscale/*.sh Tailscale/apkg.rc Tailscale/web/index.php >/dev/null 2>&1; then
    echo "ERROR: Windows (CRLF) line endings found in:"
    grep -l "$CR" Tailscale/*.sh Tailscale/apkg.rc Tailscale/web/index.php
    exit 1
fi
for f in Tailscale/*.sh; do
    sh -n "$f" || { echo "ERROR: syntax error in $f"; exit 1; }
done

rm -rf dist
mkdir -p dist

echo "Building with $RUNTIME ($IMAGE): OS $OS_VERSIONS, models: $MODELS"

"$RUNTIME" run --rm -v "$PWD:/wdpksrc" \
    -e MODELS="$MODELS" -e OS_VERSIONS="$OS_VERSIONS" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    "$IMAGE" /bin/sh -c '
cd /wdpksrc/Tailscale || exit 1
FAILED=""
for os in $OS_VERSIONS; do
    for m in $MODELS; do
        # mksapkg names its output like "Model_Tailscale_2.0.bin(12102026)" (date in
        # brackets after .bin), and OS3/OS5 builds use the same name, so collect and
        # rename after every single build.
        rm -f /wdpksrc/*.bin* /wdpksrc/Tailscale/*.bin*
        if "mksapkg-OS$os" -E -s -m "$m"; then
            n=0
            for f in /wdpksrc/*.bin* /wdpksrc/Tailscale/*.bin*; do
                [ -f "$f" ] || continue
                b=$(basename "$f")
                b=${b%%.bin*}
                mv "$f" "/wdpksrc/dist/${b}_OS${os}.bin"
                n=$((n + 1))
            done
            if [ "$n" -eq 0 ]; then
                echo "!! OS$os $m: mksapkg succeeded but produced no package file"
                FAILED="$FAILED OS$os/$m"
            else
                echo "OK OS$os $m"
            fi
        else
            echo "!! OS$os $m: mksapkg failed"
            FAILED="$FAILED OS$os/$m"
        fi
    done
done
chown -R "$HOST_UID:$HOST_GID" /wdpksrc/dist 2>/dev/null
[ -z "$FAILED" ] || echo "Failed variants:$FAILED"
'

echo
echo "Built packages:"
ls -1 dist
