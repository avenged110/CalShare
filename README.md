# CalShare

A macOS 15 application for locally syncing calendars, contacts, and reminders with other devices.

- Create a local CalDAV and CardDAV (RFC 4791, 6352) server with sync-collection, extended MKCOL, well-known discovery, and Bonjour advertisement.
- Simple setup (within the confines of Apple's clunky UX flows). Setup assistant walks you through creating an account, adding the server to your Mac (one configuration profile), and adding an iPhone or iPad (scan a QR code).
- All calendars, events, reminders, address books, and contacts are still created and managed in Apple's first-party applications.
- Server self-heals where possible. Listeners restart with backoff, a self-probe restarts a stuck server, a damaged database is repaired or restored from the newest verified backup (along with any newer items that can still be read), and damaged settings or certificate authority files are recovered from a second copy.
- Encrypted connections from a private certificate authority generated on your Mac; certificates are reissued automatically.
- Optionally create multiple accounts, each with their own content. Keep your data on your own devices and network.
- The server runs in CalShare Helper, a background application inside CalShare that starts when you log in, so devices sync whether or not CalShare itself is open. macOS restarts it if it ever quits unexpectedly, and it restarts itself if it stops responding or CalShare is updated.
- Optionally show CalShare in the MenuBar. You can also optionally close the application to the MenuBar (removing it from the Dock), and have it launch directly to the MenuBar as well.
- Automatic, verified backups every hour when anything has changed, with one-click restore. Export every calendar and address book to .ics and .vcf files.
- Share calendars and reminders lists between accounts, for viewing only or for editing, from the Accounts page. Everyone with access syncs the same content, while each account keeps its own name and color for it.
- Invitations/scheduling between accounts, shared address books, and attachments are not supported at this time.

![CalShare showing the dashboard with the overview of the services it provides and their statuses](README_hero_image.png)

## Installation and Usage

CalShare is not signed with an Apple Developer ID and is not notarized. To launch it, you can either disable Gatekeeper, remove the quarantine flag manually with the command below (using the appropriate path for your installation, of course), navigate to System Settings > Privacy & Security and click "Open Anyway" after first attempting a launch, or build it yourself with Xcode (open `CalShare.xcodeproj` in Xcode and choose Product > Build).

```sh
xattr -dr com.apple.quarantine "/Applications/CalShare.app"
```

On first launch, you must grant CalShare Helper "Local Network" permission either from Apple's TCC popup alert or in System Settings > Privacy & Security > Local Network in order for the server to be discoverable and reachable.

macOS will also notify you that CalShare added a background item. That is CalShare Helper; it must stay turned on in System Settings > General > Login Items & Extensions for devices to sync. If you use a firewall such as Little Snitch, allow incoming connections for CalShare Helper rather than for CalShare.

Because CalShare Helper can only serve content to clients while the Mac is awake and you are logged in, it is highly recommended that you enable the setting to keep the server awake at all times (attached displays can still sleep, even if the Mac itself does not).

When you upgrade from a version without CalShare Helper, your data is moved to it the first time you open CalShare, and devices don't need to be set up again. The original files are kept for 30 days in a folder named "Before CalShare Helper" in CalShare's container.

To uninstall, turn off "CalShare helper" under "Troubleshooting" in CalShare's Settings, quit CalShare, and then move it to the Trash.

If you build CalShare yourself, choose your own signing certificate for both the CalShare and CalShare Helper targets. CalShare and its helper only accept connections from each other, which they verify by that certificate.

## System Requirements and Security

- macOS 15.6.0 or later, Apple Silicon only.
- "Local Network" permission for CalShare Helper via Apple's TCC system.
- Sandboxed, uses Apple's Hardened Runtime, and is compliant with Swift 6 (Strict Concurrency and Strict Memory Safety); built against Xcode 26.3.
- Clients must support TLS 1.3 to be able to authenticate with CalShare.
- Clients sync while the server (the host Mac) is awake and reachable on the local network (using the Mac's `.local` name); to sync away from home, add a remote hostname that reaches the host Mac (for example a Tailscale name) in Settings.
- Accepts incoming connections on two ports (by default, 8443 for calendars and contacts over TLS and 8080 for setup links, the certificate, and discovery redirects only).

## Support

If you find a bug, please report it here on GitHub and I will try to fix it. If it affects macOS 15, I will try harder. Please be as thorough in your reporting as you can.

You're welcome to request features or changes if you're so-inclined, and I will give such requests due consideration, but just know that this application was built first and foremost for an audience of one and I consider it largely feature-complete at this time.

CalShare is available in English only, by design.

## Note

I am not a software engineer; all of the code for this project was written by Anthropic's Claude models. That said, I use all of the applications under this account regularly in my daily life, so while they're not perfect, I'm confident in their efficacy and general reliability.

## License

CalShare is free software, licensed under the GNU General Public License, version 3 only (GPL-3.0-only). Copyright © 2026 avenged110. The full license text is in `COPYING`.
