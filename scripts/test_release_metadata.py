"""Synthetic-only checks: no network, credentials, Xcode, or App Store Connect needed."""
import unittest

from validate_release_metadata import check


class MetadataTests(unittest.TestCase):
    template = {"IOSBoxPrivacyPolicyURL": "$(IOSBOX_PRIVACY_URL)", "IOSBoxSupportEmail": "$(IOSBOX_SUPPORT_EMAIL)"}
    settings = {"IOSBOX_PRIVACY_URL": "https://publisher-fixture.dev/fugue/privacy",
                "IOSBOX_SUPPORT_EMAIL": "help+fugue@publisher-fixture.dev"}

    def test_plausible_values_are_accepted_without_network(self):
        self.assertEqual(check(self.settings, self.template), [])

    def test_missing_settings_report_both_keys(self):
        errors = check({}, self.template)
        self.assertEqual(len(errors), 2)
        self.assertIn("IOSBOX_PRIVACY_URL", errors[0])
        self.assertIn("IOSBOX_SUPPORT_EMAIL", errors[1])

    def test_placeholders_and_invalid_values_are_rejected(self):
        for key, cases in {
            "IOSBOX_PRIVACY_URL": ["http://publisher-fixture.dev", "https://sub.example.com/",
                                   "https://localhost/privacy", "https://127.0.0.1/", "$(PUBLIC_POLICY)",
                                   "https://user:pass@publisher-fixture.dev/", "https://publisher-fixture.dev:bad/"],
            "IOSBOX_SUPPORT_EMAIL": ["FILL_ME", "help@example.org", "help@demo.invalid",
                                     "help@localhost", "two@@publisher-fixture.dev", "$(PUBLIC_EMAIL)"],
        }.items():
            for value in cases:
                with self.subTest(key=key, value=value):
                    self.assertEqual(len(check(dict(self.settings, **{key: value}), self.template)), 1)

    def test_bundle_template_cannot_drop_effective_setting(self):
        self.assertEqual(len(check(self.settings, dict(self.template, IOSBoxPrivacyPolicyURL=""))), 1)


if __name__ == "__main__":
    unittest.main()
