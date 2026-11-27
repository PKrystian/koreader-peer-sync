# KOReader Peer Sync

A KOReader Lua plugin for sharing reading progress, annotations and books directly between KOReader devices on the same Wi-Fi network.

The first target is a jailbroken Kindle running KOReader 2026.07.1 and a desktop KOReader instance. On Windows, KOReader runs through WSL; macOS has a KOReader desktop build, but the current installation guide uses a GitHub Actions artifact rather than a regular release download. The plugin is experimental.

## Features

- Synchronize EPUB reading locations and pages in PDF, comics and other supported formats.
- Merge highlights, notes and bookmarks stored in KOReader's document metadata.
- Browse supported books shared by another KOReader device.
- Download a missing book directly from its peer.
- Discover peers on the local network, with manual IP entry when discovery is unavailable.
- Configure automatic synchronization, shared folders and a common device key.

Every device runs its own small listener. There is no central server, account or cloud service.

## Compatibility

- Development target: KOReader 2026.07.1. Other versions are not verified.
- The same plugin must be installed on every participating KOReader instance.
- First target platforms: jailbroken Kindle, macOS desktop, and Windows through WSL.
- The peer catalog lists EPUB, PDF, CBZ, FB2, MOBI and other supported book formats from the shared folders. Books missing from the receiving device appear first.

Other KOReader devices may work, but have not been checked. There is no iOS reading client; an iPhone can provide the Wi-Fi hotspot for a demonstration.

## Install

Copy the complete **peer_sync.koplugin** folder into the **plugins** directory inside each KOReader installation, then restart KOReader.

On Kindle, the usual destination is:

~~~text
/mnt/us/koreader/plugins/peer_sync.koplugin/
~~~

On macOS, copy the complete folder into `~/Library/Application Support/koreader/plugins/peer_sync.koplugin/`. On other KOReader desktop builds, copy it into that instance's `plugins` directory. Do not copy only **main.lua**; the folder also contains the plugin manifest and Lua modules.

For Windows, use KOReader under [WSL](https://github.com/koreader/koreader/wiki/Install-on-Windows-with-WSL). WSL 2 may need LAN networking and firewall configuration before other devices can reach the plugin. For macOS, follow the [KOReader installation guide](https://github.com/koreader/koreader/wiki/Installation-on-MacOS); the current guide retrieves the Apple Silicon build from GitHub Actions and requires a GitHub account. A step-by-step guide for the Kindle and Mac hotspot setup is in [docs/setup-mac-kindle.md](docs/setup-mac-kindle.md).

## Configure

Open **Tools → Peer Sync → Settings** on each device.

1. Set the same shared key on every device. Use at least 12 characters.
2. Set the shared library folder to the folder containing books for that device. If left blank, the plugin shares the download folder and the currently open book.
3. Set the download folder. It can be the same as the library folder if downloaded books should appear there.
4. Enable automatic sync if desired.
5. Connect the devices to the same Wi-Fi network and use **Find nearby devices**. If discovery does not work, add the other device's IP address and port manually.

The default TCP port is **52177**; UDP discovery uses port **52178**. A desktop firewall may ask to allow KOReader on the private network.

## How it works

See [Architecture](docs/architecture.md) for the local protocol and metadata behavior, and [Security](docs/security.md) for network exposure and limitations.

## Current status

This is an experimental implementation. It still needs a two-device check with the Kindle Paperwhite 7th generation and a desktop KOReader installation. Windows WSL networking, large-library scan time, annotation merging and behavior on a phone hotspot depend on the actual devices and network.

## License

MIT. See [LICENSE](LICENSE).
