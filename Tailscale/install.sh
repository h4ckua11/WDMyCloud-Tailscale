#!/bin/sh

SRC_PATH=$1
APP_PATH=$2
ARCH="arm"
XML_FILE="$APP_PATH/Tailscale/apkg.xml"

mv $SRC_PATH $APP_PATH

cd "$APP_PATH/Tailscale"

if [ -f "$XML_FILE" ]; then
    TS_VERSION=$(grep "<version>" "$XML_FILE" | sed -n 's/.*<version>\(.*\)<\/version>.*/\1/p')
else
    TS_VERSION="1.94.2"
fi

if [ ! -f "tailscaled" ]; then
    wget --no-check-certificate "https://pkgs.tailscale.com/stable/tailscale_${TS_VERSION}_${ARCH}.tgz" -O tailscale.tgz
    
    tar xzf tailscale.tgz
    
    mv tailscale_${TS_VERSION}_${ARCH}/tailscale .
    mv tailscale_${TS_VERSION}_${ARCH}/tailscaled .
    
    rm -rf tailscale_${TS_VERSION}_${ARCH} tailscale.tgz
fi

if [ ! -d "tailscale_lib" ]; then
    mkdir "tailscale_lib"
fi

exit 0