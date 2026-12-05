# oneclick-opencode-ci

A CI harness for a public one-click installer that sets up the [OpenCode](https://github.com/anomalyco/opencode) desktop app
(pinned to v2.4.4) and writes its configuration file for an OpenAI-compatible relay service.

The workflows run on GitHub-hosted runners only, against **mock servers**: there are no real keys, no secrets, no Actions
secrets and no private hosts in this repository. All keys in the tree are obvious fakes.

| Workflow | What it does |
|---|---|
| `windows-e2e` | Builds the Windows installer (C#, `/define:CARD`), runs it against a mock claim/report server and lets it install the **real** OpenCode v2.4.4 (silent `/S`), then asserts registry entry, files, config, shortcut, ripgrep, request shape and an idempotent second run. |
| `mac-e2e` | Runs the real `mac.sh` (system bash 3.2) against the same mock server with the **real** official dmg, then asserts Gatekeeper/codesign results, files, config and an idempotent second run. Apple-silicon and Intel runners. |
| `m5-facts` | Collects first-run facts of the stock OpenCode release (silent install, per-user vs admin, shortcut names, signatures, updater switch, config loading, exact HTTP request bodies sent to an OpenAI-compatible endpoint, ripgrep lookup with github.com blocked). Raw logs and captured request bodies are uploaded as artifacts. |

Layout: `deploy/jichuan/oneclick-installer` (Windows installer source), `frontend/public/i/mac.sh` (macOS script),
`mock/` (mock claim/mirror server and fake OpenAI-compatible server), `samples/` (rendered `opencode.json` examples),
`scripts/` (test drivers and the pre-push secret scan).

Downloads are the official release assets (OpenCode from `anomalyco/opencode`, ripgrep from `BurntSushi/ripgrep`); the
installer under test verifies pinned SHA-256 hashes itself.

No license is granted for the installer sources in this repository; they are published for transparency of the CI results.
Third-party components are listed in `THIRD_PARTY_NOTICES.md`.
