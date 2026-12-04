cask "prmonitor" do
  version "1.0.5"
  sha256 "11fcda450d46753e0b7dcd7c0d3e60c5365d61958d8b0f8ebeb3378c76ea987a"

  if ENV["HOMEBREW_GITHUB_API_TOKEN"].to_s.empty?
    url "https://github.com/lukaszciechanowicz/prmonitor/releases/download/v#{version}/PRMonitor-#{version}-arm64.zip"
  else
    url "https://api.github.com/repos/lukaszciechanowicz/prmonitor/releases/assets/831389094",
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
