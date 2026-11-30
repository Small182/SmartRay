# Direct media import research

## Verified upstream behavior
- https://github.com/yass-dev/rayban-meta-mac (AGPL-3.0): Bluetooth lists captures; glasses create a temporary Wi-Fi AP; client opens an authenticated TCP session, receives original HEIC/HEVC and validates size/checksum. Reported 7–8 MB/s on Gen 2. Wi-Fi handoff drops the BLE session; ordinary internet may be unavailable during import.
- https://github.com/macedonga/visor (AGPL-3.0): Android implementation; only one owner session at a time. The upstream onboarding requires Meta approval and owner credentials. No upstream client credentials or keys are included here.
- https://github.com/Bayou-Brains/visor-ios could not be accessed (404).

## iOS implementation stages
1. Passive CoreBluetooth discovery (implemented), no pairing or ownership transfer.
2. Establish a supported authorized owner session; investigate legitimate onboarding and compatibility with Meta DAT before proceeding. Do not reuse official application credentials or transfer ownership automatically.
3. Join the temporary network using NEHotspotConfiguration where provisioning permits it, open an authenticated media session, receive selected original files, verify integrity and leave the temporary network.
4. Hand the verified local file to analysis immediately; persist original independently and reconnect internet before cloud AI if necessary. Never delete captures by default.

No upstream AGPL implementation code has been copied. Direct media listing and transfer are not implemented. Physical device tests and signing/entitlement verification are required.
