# ArshPunisher's Homebrew tap

[Ferrocast](https://github.com/ArshPunisher/ferrocast): alerts, overlays, chat and moderation for Twitch, YouTube and Kick.

```sh
brew install --cask arshpunisher/tap/ferrocast
```

[Fuselane](https://github.com/ArshPunisher/fuselane) downloads one file over every network you have at once (Wi-Fi, Ethernet, a USB-tethered phone) and fuses the parts into one file.

```sh
brew install --cask arshpunisher/tap/fuselane
```

Each cask pins a published release by its SHA-256. The apps are open source and signed with the project's own certificate, not notarized by Apple, so the casks clear the quarantine flag after installing and macOS does not block the first open.

## Updates

The casks update themselves. When a new stable release of Ferrocast or Fuselane is published, a workflow in this repo checks its SHA-256 and updates the cask, usually within about an hour. Drafts and prereleases are ignored.

The easiest way to update is from inside the app (Settings). `brew upgrade --cask arshpunisher/tap/ferrocast` (or `fuselane`) also works once the cask has caught up.
