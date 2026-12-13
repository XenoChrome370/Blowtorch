cask "blowtorch" do
  version "1.0.0"
  sha256 "REPLACE_WITH_THE_DMG_SHA256"

  url "https://github.com/OWNER/blowtorch/releases/download/v#{version}/Blowtorch-#{version}.dmg"
  name "Blowtorch"
  desc "Headless WebKit browser that agents drive from a CLI"
  homepage "https://github.com/OWNER/blowtorch"

  depends_on macos: ">= :sonoma"

  # The DMG contains the accessory daemon bundle and the `bt` client.
  app "blowtorchd.app"
  binary "bt"

  zap trash: [
    "~/.blowtorch",
    "~/Library/WebKit/app.blowtorch.daemon",
    "~/Library/HTTPStorages/app.blowtorch.daemon",
    "~/Library/WebKit/blowtorchd",
    "~/Library/HTTPStorages/blowtorchd",
    "~/Library/Caches/blowtorchd",
  ]
end
