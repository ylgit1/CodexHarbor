# Bundled geographic rule data

Mihomo uses these two V2Fly datasets for routing. The files match the SHA-256
digests published on their release pages. The packaging script verifies both
files and includes their licenses beside the runtime.

| Packaged file | Upstream release and source | License |
| --- | --- | --- |
| `geoip.dat` | `geoip-only-cn-private.dat` from [V2Fly GeoIP 202611080027](https://github.com/v2fly/geoip/releases/tag/202611080027) · [source](https://github.com/v2fly/geoip/tree/202611080027) | CC BY-SA 4.0 |
| `geosite.dat` | `dlc.dat` from [V2Fly Domain List Community 20261130013709](https://github.com/v2fly/domain-list-community/releases/tag/20261130013709) · [source](https://github.com/v2fly/domain-list-community/tree/20261130013709) | MIT |

The packaged filenames differ from the upstream names. The built-in geographic rules load the CN data.
V2Fly GeoIP includes [IP Geolocation by DB-IP](https://db-ip.com),
licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
