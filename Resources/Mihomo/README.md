# Bundled Mihomo runtime — release audit

- Upstream: https://github.com/MetaCubeX/mihomo
- Pinned upstream release: https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.33
- Exact-version source: https://github.com/MetaCubeX/mihomo/tree/v1.19.33
- Official arm64 asset: \`mihomo-darwin-arm64-v1.19.33.gz\`
- Published archive SHA-256: \`060b64b0f2c9a310831db0fe4adb2878de67bfa606c311813c1f13966aa504b6\`
- Local bundled uncompressed SHA-256: \`f3e8ae41397c08cbf900ce1f7c8a168285d29954e9bca5d84d69a2b2561adfe9\`
- Local version output: Mihomo Meta v1.19.33 darwin arm64, go1.26.10, tag with_gvisor.
- License: GNU GPL v3 (see LICENSE).

The archive downloaded from the pinned release on 2026-11-27 matched the
published SHA-256. The decompressed binary matched the bundled executable's
SHA-256. The release points to upstream revision `3f27ef3`.

## Before distributing a binary release

1. Verify and retain the exact official archive and its published digest; compare
   the decompressed artifact with the unsigned bundled binary.
2. Record the exact upstream source revision, build settings, applicable
   dependency licenses and any local changes. Code signing may alter the Mach-O
   binary, so preserve the unsigned hash and separately validate the signed copy.
3. Ensure recipients can obtain the complete Corresponding Source for the binary
   under GPLv3 section 6, including necessary build scripts and source
   dependencies as applicable. An upstream tag link alone is not an assertion
   that this requirement has been met. Retain the corresponding source or
   document verified equivalent access alongside the download.
4. Include license texts and third-party notices for Mihomo and the
   redistributed GeoIP and GeoSite data. Verify the data sources and
   applicable notices independently.
5. Confirm the final signed DMG contains the notices and the published source
   access instructions. Do not mark distribution compliance as passed before
   these checks are complete.

GPLv3: https://www.gnu.org/licenses/gpl-3.0.html
Mihomo runs as a separate executable that the application controls locally.
