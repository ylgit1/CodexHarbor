# Bundled Mihomo runtime

Mihomo v1.19.33 runs as a separate executable controlled by Codex Harbor.
The bundled arm64 executable matches the decompressed official archive.
Packaging adds a code signature to that executable.

- [Official v1.19.33 release](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.33)
- [Source tree at 3f27ef39f8c96bbfbc8b0b9bb10f5c9ef60149d8](https://github.com/MetaCubeX/mihomo/tree/3f27ef39f8c96bbfbc8b0b9bb10f5c9ef60149d8)
- Official archive `mihomo-darwin-arm64-v1.19.33.gz` SHA-256 `060b64b0f2c9a310831db0fe4adb2878de67bfa606c311813c1f13966aa504b6`
- Uncompressed executable SHA-256 `f3e8ae41397c08cbf900ce1f7c8a168285d29954e9bca5d84d69a2b2561adfe9`
- Build reported by the executable `darwin arm64, go1.26.10, with_gvisor`
- GNU GPL version 3, included in `LICENSE`

The `Mihomo-v1.19.33-source.tar.gz` attachment alongside the v0.1.40 preview contains the exact upstream source, Makefile, build workflows, and pinned Go module manifests.
The same archive is available from the [upstream source download](https://github.com/MetaCubeX/mihomo/archive/refs/tags/v1.19.33.tar.gz).
Use the upstream build workflow and its `go.mod` and `go.sum` to obtain the corresponding dependency versions.
