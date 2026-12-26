#!/bin/sh
# Downloads a file, or takes it from the cache of packaging/cache, if there is one. A file that
# does not match stops the build.
# Usage: packaging/download.sh URL SHA256 FILE
set -eu

. "$(dirname "$0")/cache/guest.sh"
cache_get "$2" "$3" || curl --fail --silent --show-error --location --retry 3 --output "$3" "$1"
echo "$2  $3" | sha256sum --check
cache_put "$2" "$3"
