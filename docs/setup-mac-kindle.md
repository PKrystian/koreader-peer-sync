# Mac + Kindle setup

This guide sets up this experimental plugin on an Apple Silicon Mac and a jailbroken Kindle running KOReader. The plugin must be installed on both devices. The project targets KOReader 2026.07.1. For the current M1 setup, the Kindle reports 2026.07.1 and the Mac build is the official KOReader 2026.07.2-359 build from 2026-11-26; this pair still needs a live sync check.

## 1. Install KOReader on the Mac

KOReader does not currently publish a macOS app in its release assets. Its [official macOS guide](https://github.com/koreader/koreader/wiki/Installation-on-MacOS) says to download the `arm64` macOS artifact from a KOReader workflow run. Downloading that artifact requires a GitHub account. The current M1 build came from [Release workflow run 66](https://github.com/koreader/koreader/actions/runs/45930415804): `koreader-macos-11.0-arm64-v2026.07.2-359-gb32d91a_2026-11-26.7z`. Its verified SHA-256 is `a82c01f0e42659dadc7613e118fb2ccee4b603e4cb50a8c1198f0c9632f06443`. Extract the archive, move `KOReader.app` to `/Applications` or `~/Applications`, and open it once. The app uses an ad-hoc signature and is not notarized, so macOS may require the one-time **Open Anyway** action in **System Settings → Privacy & Security**.

GitHub Actions artifacts expire. For a future setup, open a recent successful KOReader **Release** workflow run and download the `macOS 11.0 ARM64` artifact. Confirm its SHA-256 against the artifact digest shown on GitHub before installing it.

## 2. Install the plugin on the Mac

Copy the entire `peer_sync.koplugin` folder from this repository or from the supplied zip to:

~~~text
~/Library/Application Support/koreader/plugins/peer_sync.koplugin/
~~~

Create the `plugins` folder if it does not exist. Keep the folder name exactly `peer_sync.koplugin`. Start KOReader and check **Tools → Peer Sync**. If it does not appear, close KOReader fully, check the folder path and name, then reopen it.

## 3. Install the plugin on the Kindle

Connect the Kindle to the Mac with USB. If the project plugin is not already installed, copy the whole `peer_sync.koplugin` folder to:

~~~text
/mnt/us/koreader/plugins/peer_sync.koplugin/
~~~

If `plugins` does not exist, create it. Eject the Kindle safely, restart KOReader, and confirm **Tools → Peer Sync** appears.

## 4. Configure both devices

Connect the Mac and Kindle to the same iPhone Personal Hotspot. In **Tools → Peer Sync → Settings** on each device:

1. Give each device a distinct name, such as `MacBook` and `Kindle`.
2. Enter the same shared key on both. Use at least 12 characters; a unique random phrase is better.
3. Leave the library folder blank unless you want to share a whole folder. The currently open book and the plugin's download folder are shared by default.
4. Leave automatic sync on.
5. Choose **Find nearby devices** and add the other device. Do this on both devices so each can initiate sync.

If discovery finds nothing, first check that both devices are still connected to the hotspot and that KOReader is open and awake on both. The plugin uses TCP port `52177` and UDP discovery port `52178`. Allow KOReader's incoming local-network connection if macOS Firewall asks.

Peer IP addresses can change when a device reconnects or switches Wi-Fi networks. If a peer times out, refresh its current address in KOReader's **Network info** and replace the old peer entry. Do not use the iPhone's address or the other reader's address as the Kindle IP.

While the Kindle is connected over USB and mounted by macOS as a drive, KOReader is stopped on the Kindle and cannot listen on port `52177`. Safely eject and unplug it, reopen KOReader, and leave it awake on the hotspot before testing sync.

The peer library lists supported books in the configured library and download folders, plus the current book. If the library is empty, set **Shared library folder path** to a folder containing books you want to share.

To pair manually, get the Kindle's IPv4 address in KOReader: open the top menu, choose **Settings** (gear), open **Network**, then tap **Network info**. On the Mac, find its current address in **System Settings → Network → Wi-Fi → Details → TCP/IP → IP Address**. Then on the Mac open **Tools → Peer Sync → Add peer by address** and enter `KINDLE_IP:52177`. On the Kindle, use the same menu and enter `MAC_IP:52177`. Add the other device on both readers so either one can start a sync. KOReader also lists **Show network info** as a built-in action in its [user guide](https://koreader.rocks/user_guide/).

## 5. Sync progress or download a missing book

If both devices have the same copy, open the book on both. With KOReader awake on both devices, the latest reading location syncs about every eight seconds. To sync immediately, choose **Tools → Peer Sync → Sync current book** on the device you are switching to. The reader jumps directly to the synchronized EPUB location or PDF page.

If one device lacks the book, select **Tools → Peer Sync → Browse peer libraries** on that device, choose the other reader, then choose a book marked **Download to this device**. Missing books are listed first. After transfer, choose **Open book** to resume from the synchronized position or **Show in folder** to locate the file in KOReader. **Tools → Peer Sync → Open download folder** takes you back there later. For a book already in your library, you can choose **Sync progress / notes** to update its saved position before opening it.

After updating the plugin over USB, restart KOReader on both devices. Keep the Kindle unplugged and awake on the same Wi-Fi as the Mac.
