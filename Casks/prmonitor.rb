cask "prmonitor" do
  version "1.0.1"
  sha256 "9bfb042a506931f91e74918ac438c86b078025deff2d672bd916c9b9a4be1cc1"

  if ENV["HOMEBREW_GITHUB_API_TOKEN"].to_s.empty?
    url "https://github.com/lukaszciechanowicz/prmonitor/releases/download/v#{version}/PRMonitor-#{version}-arm64.zip"
  else
    url "https://api.github.com/repos/lukaszciechanowicz/prmonitor/releases/assets/828936599",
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
