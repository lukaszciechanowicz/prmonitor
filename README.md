# PRMonitor

My GitHub PRs and Spacelift stacks status monitor—keeping an eye on things from the macOS menu bar, even after merge. Draft PRs are ignored. Expand a PR for checks and approvers.

![Idle](assets/status/github-idle.svg) idle · ![Waiting](assets/status/github-waiting.svg) waiting · ![Approved](assets/status/github-approved.svg) approved · ![Failed](assets/status/github-failed.svg) failed.

The colored icon gently blinks. Blinking and quiet clicks are optional; preview the click with the speaker button in Settings. Right-click to pause. Filters: **All**, **Needs attention**, **Healthy**.

Built to support a larger project that generates hundreds of PRs. As [Maciek](https://maciek.lewkowi.cz/) put it: **“You have to turn sadness into anger, and anger into pull requests.”**

**Definitely not production-ready:** a caffeine-powered polling loop built for me, so I can stop rage-refreshing my PRs.

```sh
brew tap lukaszciechanowicz/prmonitor https://github.com/lukaszciechanowicz/prmonitor.git
brew trust --cask lukaszciechanowicz/prmonitor/prmonitor
brew install --cask lukaszciechanowicz/prmonitor/prmonitor
# Update:
brew update && brew upgrade --cask lukaszciechanowicz/prmonitor/prmonitor
```

Open **Settings → Browser / SSO** for GitHub and Spacelift/Okta. Organization approval may be required; expired Spacelift sessions need sign-in again. Tokens/API keys are alternatives.

Apple Silicon · macOS 14+ · ad-hoc signed, not notarized (first launch may require **Privacy & Security → Open Anyway**).

![PR monitor](assets/screenshots/pull-requests.png)
![Settings](assets/screenshots/preferences.png)

Build: `./scripts/build-app.sh` · Test: `./scripts/test.sh` · Release: `./scripts/package-release.sh`, then `./scripts/publish-release.sh dist/PRMonitor-<version>-arm64.zip`; commit/push the generated cask. [GitHub mark license](Sources/PRMonitor/Resources/Octicons-LICENSE.txt).
