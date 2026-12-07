#!/usr/bin/env bash
# Build agent/build/ibkr-cli-login-agent.jar.
#
# Needs a Java 11+ runtime that includes the jdk.compiler and jdk.jartool
# modules (Fedora's java-*-openjdk does). The classes are compiled against the
# Gateway's own bundled Java 17 runtime, so they load in the Gateway.
set -euo pipefail

cd "$(dirname "$0")"

jre17=$(ls -d "$HOME"/.local/share/i4j_jres/*/17.*/ 2>/dev/null | head -1)
if [[ -z "$jre17" ]]; then
    echo "No bundled Java 17 runtime found under ~/.local/share/i4j_jres (is IB Gateway installed?)" >&2
    exit 1
fi

rm -rf build
java -m jdk.compiler/com.sun.tools.javac.Main \
    --system "${jre17%/}" -source 17 -target 17 -Xlint:all \
    -d build/classes src/ibkrclilogin/LoginAgent.java
java -m jdk.jartool/sun.tools.jar.Main \
    --create --file build/ibkr-cli-login-agent.jar --manifest MANIFEST.MF -C build/classes .
echo "Built $(pwd)/build/ibkr-cli-login-agent.jar"
