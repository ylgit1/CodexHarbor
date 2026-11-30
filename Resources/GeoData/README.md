# Bundled geographic rule data

Mihomo uses GeoIP and GeoSite for routing. The current files first appeared in
repository commit `629781a`. The working copy moved them from `Resources/Xray`
to `Resources/GeoData`.

On 2026-11-27, the Xray-core v26.3.27 macOS arm64 archive matched the published
SHA-256 `2e93a67e8aa1936ecefb307e120830fcbd4c643ab9b1c46a2d0838d5f8409eaf`.
Both data files inside that archive had different SHA-256 hashes from the files
in this repository. That release's [asset workflow](https://github.com/XTLS/Xray-core/blob/v26.3.27/.github/workflows/scheduled-assets-update.yml)
names Loyalsoldier/v2ray-rules-dat, but the exact source and applicable notices
for the files in this repository remain unverified.

`Scripts/build-app.sh` validates each file against the architecture-specific SHA256SUMS before packaging it beside Mihomo.
