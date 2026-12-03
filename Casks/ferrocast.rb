cask "ferrocast" do
  version "3.8.6"
  sha256 "1a742251beb1b8b64fd8341787255321460013a39f3c7c12e0a4fda0709774a4"

  url "https://github.com/ArshPunisher/ferrocast/releases/download/v#{version}/Ferrocast_#{version}_universal.dmg"
  name "Ferrocast"
  desc "Alerts, overlays, chat and moderation for Twitch, YouTube and Kick"
  homepage "https://ferrocast.clearcraftlabs.com/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :ventura

  app "Ferrocast.app"

  # Open source, signed with the project's own certificate, not notarized (no paid
  # Apple account, by policy).
  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/Ferrocast.app"]
  end

  # The Ferrocast data folder (settings, designs, clips) is left in place on purpose.
  zap trash: [
    "~/Library/Application Support/com.clearcraftlabs.ferrocast",
    "~/Library/Caches/com.clearcraftlabs.ferrocast",
    "~/Library/LaunchAgents/Ferrocast.plist",
    "~/Library/Preferences/com.clearcraftlabs.ferrocast.plist",
    "~/Library/WebKit/com.clearcraftlabs.ferrocast",
  ]
end
