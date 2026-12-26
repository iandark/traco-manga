#!/bin/sh
# Prints which Java this is, one "name value" per line, enough to find its source and to tell two
# builds of the same version apart. For SNAP_BUILD_INFO and FLATPAK_BUILD_INFO. The package has another
# libjvm.so, without symbols: "original" is the one of the JDK, "embedded", the one distributed.
# Usage: packaging/java-info.sh JAVA_HOME EMBEDDED_JRE
set -eu

home="$(readlink -f "${1:?Usage: packaging/java-info.sh JAVA_HOME EMBEDDED_JRE}")"
embedded="${2:?Usage: packaging/java-info.sh JAVA_HOME EMBEDDED_JRE}/lib/server/libjvm.so"
properties="$("$home/bin/java" -XshowSettings:properties -version 2>&1)"
property() { printf '%s\n' "$properties" | sed -n "s/^ *$1 = //p" | head -n 1; }
sum() { sha256sum "$1" | cut -d' ' -f1; }

vendor="$(property java.vendor)"
version="$(property java.runtime.version)"
# Only from a package, whose source sources.py can find.
package="$(dpkg-query --search "$home/bin/java")"
package="${package%%:*}"   # PACKAGE:ARCHITECTURE: FILE
# shellcheck disable=SC2016 # fields of dpkg-query, not variables
origin="$(dpkg-query --show --showformat 'package ${Package} ${Version} ${Architecture} source ${source:Package} ${source:Version}' "$package")"
[ -f "$embedded" ] && [ -f "$home/lib/server/libjvm.so" ] || { echo "No libjvm.so in $home or $2" >&2; exit 1; }
echo "java-vendor ${vendor:?not in the properties of Java}"
echo "java-version ${version:?not in the properties of Java}"
echo "java-origin $origin"
echo "java-libjvm-original sha256:$(sum "$home/lib/server/libjvm.so")"
echo "java-libjvm-embedded sha256:$(sum "$embedded")"
