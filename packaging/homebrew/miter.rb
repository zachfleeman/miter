cask "miter" do
  version "@VERSION@"
  sha256 "@SHA256@"

  url "https://github.com/@REPO@/releases/download/v#{version}/Miter-#{version}.zip"
  name "Miter"
  desc "Tiling window manager with Hyprland/Omarchy-style keys"
  homepage "https://github.com/@REPO@"

  depends_on macos: ">= :ventura"

  app "Miter.app"
  binary "#{appdir}/Miter.app/Contents/MacOS/miter"

  uninstall launchctl: "dev.miter",
            quit:      "dev.miter"

  zap trash: [
    "~/.config/miter",
    "~/Library/Application Support/miter",
    "~/Library/LaunchAgents/dev.miter.plist",
    "~/Library/Logs/miter.log",
    "~/Library/Logs/miter.old.log",
  ]

  caveats <<~EOS
    Miter needs Accessibility permission:
      System Settings › Privacy & Security › Accessibility › Miter
    Start it at login:
      miter service install && miter service start
    Settings: the menu bar › Settings…, or ~/.config/miter/config.toml (rift's format).
  EOS
end
