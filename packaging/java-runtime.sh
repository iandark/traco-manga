#!/bin/sh
# Makes the Java that goes in the Flatpak and in the Snap: the one of the JDK, whole, without the
# debugging symbols, the manuals and the headers. Nothing of its code is changed. sources.py puts this
# file with the source code of that Java, because the license asks for how it was made too.
# Usage: packaging/java-runtime.sh JAVA_HOME OUTPUT
set -eu

exec "${1:?Usage: packaging/java-runtime.sh JAVA_HOME OUTPUT}/bin/jlink" --add-modules ALL-MODULE-PATH --strip-debug \
    --no-man-pages --no-header-files --compress=zip-6 --output "${2:?Usage: packaging/java-runtime.sh JAVA_HOME OUTPUT}"
