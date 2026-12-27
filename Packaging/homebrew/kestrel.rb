cask "kestrel" do
  version "0.1.0"
  sha256 :no_check # Replace with release SHA-256 on tagged build

  url "https://github.com/kestrel-browser/kestrel/releases/download/v#{version}/Kestrel-#{version}-arm64.dmg"
  name "Kestrel"
  desc "Lightweight native macOS browser with adblock-rust shields and CaMeL agent security"
  homepage "https://github.com/kestrel-browser/kestrel"

  depends_on macos: ">= :sequoia"
  depends_on arch: :arm64

  app "Kestrel.app"
  binary "#{appdir}/Kestrel.app/Contents/MacOS/kestrel"

  zap trash: [
    "~/Library/Application Support/Kestrel",
    "~/Library/Preferences/dev.kestrel.browser.plist",
    "~/Library/Caches/dev.kestrel.browser",
  ]
end
