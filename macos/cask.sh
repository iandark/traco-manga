#!/bin/sh
# Writes the Homebrew cask of a published release, for the file Casks/traco.rb of the tap.
# usage: cask.sh FOLDER   (with the disk image of the release)
set -eu

here=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
version=$(python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["package"]["version"])' "$here/../Cargo.toml")
image=${1:?usage: cask.sh FOLDER}/traco-v$version-macos-arm64.dmg
[ -f "$image" ] || { echo "$image is missing" >&2; exit 1; }

cat <<CASK
cask "traco" do
  version "$version"
  sha256 "$(shasum -a 256 "$image" | cut -d' ' -f1)"

  url "https://github.com/iandark/traco-manga/releases/download/v#{version}/traco-v#{version}-macos-arm64.dmg"
  name "Traçô"
  desc "Native manga and comic reader, with extensions through Suwayomi-Server"
  homepage "https://traco-manga.pages.dev"

  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "Traco.app"

  zap trash: [
    "~/Library/Application Scripts/dev.pages.traco-manga.Traco",
    "~/Library/Application Scripts/dev.pages.traco-manga.Traco.Decoder",
    "~/Library/Containers/dev.pages.traco-manga.Traco",
    "~/Library/Containers/dev.pages.traco-manga.Traco.Decoder",
  ]
end
CASK
