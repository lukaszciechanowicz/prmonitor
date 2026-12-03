# PRMonitor

Your GitHub PRs and Spacelift stacks in the macOS menu bar—even after merge. White: idle · yellow: waiting · green: approved · red: failed. Optional pulsing/clicks; right-click to pause.

```sh
brew tap lukaszciechanowicz/prmonitor https://github.com/lukaszciechanowicz/prmonitor.git
brew trust --cask lukaszciechanowicz/prmonitor/prmonitor
brew install --cask lukaszciechanowicz/prmonitor/prmonitor
# Update:
brew update && brew upgrade --cask lukaszciechanowicz/prmonitor/prmonitor
```

Public releases need **no install token**. While private, tap via `git@github.com:lukaszciechanowicz/prmonitor.git` and `export HOMEBREW_GITHUB_API_TOKEN="$(gh auth token)"`.

Open **Settings → Browser / SSO** for GitHub and Spacelift/Okta. Organization approval may be required; expired Spacelift sessions need sign-in again. Tokens/API keys are alternatives.

Apple Silicon · macOS 14+ · ad-hoc signed, not notarized (first launch may require **Privacy & Security → Open Anyway**).

![PR monitor](assets/screenshots/overview.png)
![Settings](assets/screenshots/settings.png)
![Spacelift SSO setup](assets/screenshots/spacelift.png)

Build: `./scripts/build-app.sh` · Test: `./scripts/test.sh` · Release: `./scripts/package-release.sh`, then `./scripts/publish-release.sh dist/PRMonitor-<version>-arm64.zip`; commit/push the generated cask. [GitHub mark license](Sources/PRMonitor/Resources/Octicons-LICENSE.txt).
