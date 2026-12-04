cask "ferrocast" do
  version "4.1.0"
  sha256 "e6658b08ba348440e6731d33976604664e2818261a228479bdce4c1c263161f6"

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
