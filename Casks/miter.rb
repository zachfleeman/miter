cask "miter" do
  version "0.1.0"
  sha256 "4191f9964a97817538d403c6cae2c2926dcd5c260932da5436c12f129b79a239"

  url "https://github.com/zachfleeman/miter/releases/download/v#{version}/Miter-#{version}.zip"
  name "Miter"
  desc "Tiling window manager with Hyprland/Omarchy-style keys"
  homepage "https://github.com/zachfleeman/miter"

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
