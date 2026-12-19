cask "miter" do
  version "0.1.7"
  sha256 "b3eedaea0b52dc51069d3badd417c3e76fed8ccc3c073ef62badecb0d9b04eed"

  url "https://github.com/zachfleeman/miter/releases/download/v#{version}/Miter-#{version}.zip"
  name "Miter"
  desc "Keyboard-driven tiling window manager"
  homepage "https://github.com/zachfleeman/miter"

  depends_on macos: :ventura

  app "Miter.app"
  binary "#{appdir}/Miter.app/Contents/MacOS/miter"

  # After an install or upgrade, start the login item again if there is one.
  postflight_steps do
    if_path_exists "Library/LaunchAgents/dev.miter.plist", base: :home do
      run "Miter.app/Contents/MacOS/miter", base: :appdir, args: ["service", "start"], must_succeed: false
    end
  end

  # Quit (Miter brings parked windows back first). Not `launchctl:`: Homebrew runs
  # uninstall steps on upgrade too, and that would delete the login item.
  uninstall quit: "dev.miter"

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
    Settings: the menu bar › Settings…, or ~/.config/miter/config.toml.
    Cmd is the main key: Cmd+W, Cmd+1…0, Cmd+arrows and Cmd+Tab are Miter's
    (the config's first lines list them). Something wrong? Run: miter doctor
  EOS
end
