"""Contract for the renamed app artifacts in CI, release and the Homebrew tap.

Moved out of the N3 evidence directory so the release test suite guards the
producer/validator agreement on every run (C2, M4). The app cask token is
`symaira-app`: the formula keeps the CLI token `symaira`.
"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


def text(relative: str) -> str:
    return (ROOT / relative).read_text(encoding="utf-8")


class AppReleaseNamesTests(unittest.TestCase):
    def test_release_workflow_uses_renamed_app_artifacts(self):
        workflow = text(".github/workflows/release.yml")
        for retired in (
            "SymDesk.app", "SymDesk.xcarchive", "SymDesk-${VERSION}.zip",
            "Symaira-Desktop-", "com.symaira.desktop.ios", "symdesk-app",
            "symdesk version",
        ):
            self.assertNotIn(retired, workflow, f"retired artifact {retired!r} in release.yml")
        for required in (
            "Symaira-${VERSION}.zip", "Symaira-${VERSION}-macos.dmg",
            "package.py add-app-checksums", "Symaira.app",
        ):
            self.assertIn(required, workflow, f"missing artifact {required!r} in release.yml")

    def test_ci_and_ios_release_use_renamed_app_paths(self):
        ci = text(".github/workflows/ci.yml")
        self.assertNotIn("SymDesk.app", ci)
        self.assertIn("Symaira.app", ci)
        ios = text("scripts/release-ios.sh")
        for retired in (
            "com.symaira.desktop.ios", "SymDesk.app", "SymDeskShare.appex",
            "SymDeskWidget.appex",
        ):
            self.assertNotIn(retired, ios, f"retired iOS identity {retired!r}")
        for required in (
            "com.symaira.ios", "Symaira.app", "SymairaShare.appex",
            "SymairaWidget.appex",
        ):
            self.assertIn(required, ios, f"missing iOS identity {required!r}")

    def test_app_cask_token_is_symaira_app(self):
        workflow = text(".github/workflows/release.yml")
        self.assertIn("homebrew-tap/Casks/symaira-app.rb", workflow)
        self.assertIn('cask "symaira-app" do', workflow)
        self.assertIn("git add Casks/symaira-app.rb", workflow)
        self.assertNotIn("homebrew-tap/Casks/symaira.rb", workflow)
        self.assertNotIn('cask "symaira" do', workflow)
        self.assertNotIn("git add Casks/symaira.rb", workflow)

    def test_updater_detects_the_published_cask(self):
        # The in-app updater must recognise a Homebrew install by the token the
        # release publishes, or it would replace a file Homebrew owns.
        policy = text("Sources/SymDeskApp/Updates/DeskUpdatePolicy.swift")
        self.assertIn('static let caskToken = "symaira-app"', policy)
        self.assertIn('static let legacyCaskToken = "symdesk-app"', policy)


if __name__ == "__main__":
    unittest.main()
