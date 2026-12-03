cask "prmonitor" do
  version "1.0.4"
  sha256 "4b55e7986f7adca3b7475684f31ade17d7a36d3230d810f0242e75a7ce7c6a6f"

  if ENV["HOMEBREW_GITHUB_API_TOKEN"].to_s.empty?
    url "https://github.com/lukaszciechanowicz/prmonitor/releases/download/v#{version}/PRMonitor-#{version}-arm64.zip"
  else
    url "https://api.github.com/repos/lukaszciechanowicz/prmonitor/releases/assets/829493128",
        header: [
          "Accept: application/octet-stream",
          "Authorization: Bearer #{ENV.fetch("HOMEBREW_GITHUB_API_TOKEN")}",
        ]
  end
  name "PRMonitor"
  desc "Menu bar monitor for pull requests and Spacelift stacks"
  homepage "https://github.com/lukaszciechanowicz/prmonitor"

  depends_on arch: :arm64
  depends_on macos: :sonoma
  depends_on formula: "gh"

  container type: :zip
  app "PRMonitor.app"

  caveats <<~EOS
    Ad-hoc signing is not Developer ID signing or notarization. Gatekeeper remains enabled;
    macOS may require explicit approval in System Settings > Privacy & Security after opening the app.
  EOS
end
