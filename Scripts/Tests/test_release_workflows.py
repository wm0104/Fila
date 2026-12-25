from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ReleaseWorkflowTests(unittest.TestCase):
    def test_ci_builds_only_arm64e_deb_and_tipa_and_auto_releases_on_main(self):
        text = (ROOT / '.github/workflows/ci.yml').read_text()
        self.assertIn('make _packages-release', text)
        self.assertIn('wiki.qaq.fila_${version}_iphoneos-arm64e.deb', text)
        self.assertIn('Fila_${version}.tipa', text)
        self.assertIn("if: github.event_name == 'push' && github.ref == 'refs/heads/main'", text)
        self.assertIn('needs: [test, compile, floor-audit, packages]', text)
        self.assertIn('gh release create', text)
        for forbidden in (
            'compile-sandboxed',
            '_packages-sandboxed',
            '_packages-full',
            'iphoneos-arm64.deb',
            'Fila_${version}.ipa',
            '_dSYMs.zip',
        ):
            self.assertNotIn(forbidden, text)

    def test_release_workflow_matches_arm64e_deb_and_tipa_only(self):
        text = (ROOT / '.github/workflows/release.yml').read_text()
        self.assertIn('wiki.qaq.fila_${version}_iphoneos-arm64e.deb', text)
        self.assertIn('Fila_${version}.tipa', text)
        for forbidden in (
            'iphoneos-arm64.deb',
            'Fila_${version}.ipa',
            '_dSYMs.zip',
        ):
            self.assertNotIn(forbidden, text)


if __name__ == '__main__':
    unittest.main()
