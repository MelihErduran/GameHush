#!/bin/bash
# Runs `swift test`, passing any arguments through.
#
# With only the Command Line Tools installed, SwiftPM now and then compiles a test module without
# loading the Swift Testing macro plugin and fails with "plugin for module 'TestingMacros' not
# found". Pointing the compiler at the plugin folder avoids that. Full Xcode does not need it.
set -euo pipefail
cd "$(dirname "$0")/.."

developer_dir=$(xcode-select -p 2>/dev/null || true)
plugins="$developer_dir/usr/lib/swift/host/plugins/testing"
flags=()
if [[ "$developer_dir" == */CommandLineTools && -d "$plugins" ]]; then
    flags=(-Xswiftc -plugin-path -Xswiftc "$plugins")
fi

# The ${a[@]+...} form keeps bash 3.2 from calling an empty array unbound.
exec swift test ${flags[@]+"${flags[@]}"} "$@"
