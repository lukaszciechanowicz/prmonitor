cask "prmonitor" do
  version "1.0.0"
  sha256 "3007a7a95280650c162631bc5ea04a90b769bf514497106aeb45a4adbf8b85fb"

  if ENV["HOMEBREW_GITHUB_API_TOKEN"].to_s.empty?
    url "https://github.com/lukaszciechanowicz/prmonitor/releases/download/v#{version}/PRMonitor-#{version}-arm64.zip"
  else
    url "https://api.github.com/repos/lukaszciechanowicz/prmonitor/releases/assets/828778214",
        header: [
          "Accept: application/octet-stream",
          "Authorization: Bearer #{ENV.fetch("HOMEBREW_GITHUB_API_TOKEN")}",
        ]
  end
  name "PRMonitor"
  desc "Menu bar monitor for pull requests and Spacelift stacks"
  homepage "https://github.com/lukaszciechanowicz/prmonitor"

  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"
  depends_on formula: "gh"

  container type: :zip
  app "PRMonitor.app"

  caveats <<~EOS
    Public releases need no token. Private downloads require HOMEBREW_GITHUB_API_TOKEN with read access to lukaszciechanowicz/prmonitor.
    Ad-hoc signing is not Developer ID signing or notarization. Gatekeeper remains enabled;
    macOS may require explicit approval in System Settings > Privacy & Security after opening the app.
  EOS
end
