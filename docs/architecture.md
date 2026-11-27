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
| GET | /v1/book/<book-id> | Stream a book file from the peer |

The book ID uses KOReader's partial MD5 file identity. A received book is checked against that ID before it is moved into the download folder. The server streams book data in small chunks.

## Reading state

A state record contains the position, progress fraction, update timestamp and KOReader annotations. Paged documents use page locations; reflowable documents use KOReader's location pointer.

Reading position uses the most recent update timestamp. Annotations are merged by their creation time and location; a later edited copy replaces an older copy. Other KOReader document settings are not replaced.

For the first sync, when neither device has a sync timestamp, the device where the user starts sync supplies the initial reading position.

## File catalog

Each device scans its configured shared library folder and download folder for EPUB, PDF and CBZ files. The currently open book is also shared. The catalog scan is capped at 1,500 books and 12 directory levels.

KOReader must be open and awake for the device to answer. The listener pauses during suspend and starts again on resume.

## Implementation notes

- The plugin uses KOReader's Lua plugin API, LuaSocket, RapidJSON and DocSettings.
- Book transfers, metadata requests and catalog scans run from the KOReader UI thread. Large transfers, a slow peer or a large folder can temporarily pause interaction.
- Network traffic is plain HTTP on the local network. See [Security](security.md).