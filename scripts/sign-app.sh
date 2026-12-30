#!/bin/bash
set -eu

app=${1:?Usage: sign-app.sh /path/to/PortMonitor.app}
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict --all-architectures "$app"
