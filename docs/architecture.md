# Architecture

## Device model

Each KOReader instance runs the same plugin and exposes a small TCP listener on port 52177. A UDP listener on port 52178 answers local discovery requests. Devices communicate directly; no always-on coordinator is required.

On Windows, the desktop target is KOReader running in WSL. WSL 2 uses NAT by default, so LAN access to the listener may require mirrored networking or port forwarding plus firewall rules. See [Microsoft's WSL networking guide](https://learn.microsoft.com/en-us/windows/wsl/networking).

Discovery sends the device name and KOReader device ID on the local network. Book lists and reading data require the shared key.

## Local API

The plugin currently serves these endpoints:

| Method | Path | Purpose |
| --- | --- | --- |
| GET | /v1/ping | Peer availability and name |
| GET | /v1/catalog | Supported books in configured folders |
| GET | /v1/state/<book-id> | Progress and annotations for one book |
| POST | /v1/state | Merge received progress and annotations |
| POST | /v1/exchange | Merge received state and return the result in one request |
| GET | /v1/book/<book-id> | Stream a book file from the peer |

The book ID uses KOReader's partial MD5 file identity. A received book is checked against that ID and the advertised size before it is moved into the download folder. The server and client stream book data in chunks.

## Reading state

A state record contains the position, progress fraction, update timestamp and KOReader annotations. Paged documents use page locations; reflowable documents use KOReader's location pointer.

Reading position uses the most recent position change. Opening a book, clicking Sync, saving settings and receiving the same state leave that timestamp intact. Annotations are merged by their creation time and location; a later edited copy replaces an older copy. Other KOReader document settings are not replaced.

If both copies only have positions saved before this version, the first sync uses the position with the higher progress fraction.

## File catalog

The catalog includes all supported books in the configured library and download folders, including nested folders and the current book. Copies of the same book are listed once. The receiver compares book IDs against its own folders and shows missing books first.

KOReader must be open and awake for the device to answer. The listener pauses during suspend and starts again on resume.

## Implementation notes

- The plugin uses KOReader's Lua plugin API, LuaSocket, RapidJSON and DocSettings.
- The UI scheduler advances nonblocking network requests and incoming connections together. Automatic sync runs every eight seconds while a supported book is open. It uses a two-second request timeout. Manual sync has up to ten seconds and catalog browsing has up to fifteen. Downloads allow up to thirty seconds between chunks.
- Network traffic is plain HTTP on the local network. See [Security](security.md).
