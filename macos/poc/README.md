# Continuous scrolling in AppKit

Throwaway code, until the reader has the same measurements. Measured on 2026-12-29 on a MacBook M1
Pro (120 Hz), macOS 27.3.1: with 120 pages and images in `IOSurface`, no lost frames in slow and
fast scrolling, back and in jumps, up to 288 MiB, and the visible page does not move when the real
height of others arrives. With `CGImage`, 5 to 62 lost frames per run and up to 680 MiB. It measures
the main thread and the memory of the app, not the window server.

```sh
swiftc -O -swift-version 5 webtoon/main.swift -o "$WORK/webtoon"   # WORK: any temporary directory
"$WORK/webtoon" "$WORK" surface wide
```

The comparison that chose hayro over Core Graphics, and the first version of the decoder service,
are in the commit fb3bc78.
