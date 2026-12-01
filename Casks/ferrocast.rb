cask "ferrocast" do
  version "3.8.4"
  sha256 "5d9f36a4220e2cbee007a81653f27f66bb2ec3e278a173f192def46bccf69f07"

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
