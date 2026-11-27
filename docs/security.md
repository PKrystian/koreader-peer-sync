# Security and privacy

Peer Sync sends book files, reading positions, highlights, notes and bookmarks directly over the local network. It does not send them to a hosted service.

## Shared key

Set the same shared key on each device. Requests for catalogs, state and book files are rejected when the key is missing or does not match. Device discovery still broadcasts the KOReader device name and device ID so peers can find one another. The unauthenticated /v1/ping endpoint also reports the configured device name and KOReader device ID.

The key is sent in a plain HTTP header. It is a basic access check for a trusted local network, not encryption: another device that can inspect local network traffic may be able to read it and the transferred data.

Use Peer Sync only on a Wi-Fi network you trust. The plugin is intended for a private home network or a controlled demonstration hotspot.

## Network access

- TCP port 52177 serves catalogs, book state and book files.
- UDP port 52178 is used for discovery.
- A peer with the shared key can read files in the configured library and download folder. The currently open supported book is also shared individually, even when it is outside those folders.
- Keep those folders limited to books you intend to share.

A network may block device-to-device traffic or broadcast discovery. Manual IP entry can help when broadcast is blocked, but it cannot bypass network client isolation.