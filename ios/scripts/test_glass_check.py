import unittest

from glass_check import check_liquid_glass


class GlassCheckTests(unittest.TestCase):
    def check(self, source, path="OpenCode/Core/Example.swift"):
        errors = []
        check_liquid_glass(path, source.splitlines(), errors)
        return errors

    def test_rejects_capsule_bug_including_multiline_and_width_limit(self):
        for dimensions in ("minHeight: 34", "width: 34, height: 80"):
            errors = self.check(f"""label
              .frame({dimensions})
              .glassEffect(
                .regular.interactive(),
                in: RoundedRectangle(cornerRadius: 28, style: .continuous)
              )""")
            self.assertEqual(len(errors), 1, errors)
            self.assertIn("Corner radius", errors[0])

    def test_content_clip_before_glass_is_valid_but_outer_clip_is_not(self):
        good = "label.clipShape(.capsule).openCodeGlass(in: .capsule, interactive: true)"
        self.assertEqual(self.check(good), [])
        self.assertIn("press effect", self.check(good + ".clipShape(.capsule)")[0])
        self.assertIn("press effect", self.check(good + ".clipped()")[0])
        self.assertIn("press effect", self.check(good + ".mask(Circle())")[0])

    def test_native_button_glass_and_double_glass(self):
        for style in (".buttonStyle(.glass)", ".openCodePrimaryButton()", ".openCodeGlassCircle()"):
            self.assertIn("Two glass", self.check("label.openCodeGlass(in: .circle)" + style)[0])
            self.assertIn("press effect", self.check("button" + style + ".clipped()")[0])

    def test_frames_do_not_clip_and_safe_corners_pass(self):
        self.assertEqual(self.check("label.frame(height: 44).openCodeGlass(in: .rect(cornerRadius: 22), interactive: true).frame(height: 44)"), [])
        self.assertEqual(self.check("label.openCodeGlass(in: .circle, interactive: false).clipShape(.circle)"), [])

    def test_ignores_comments_strings_and_separate_views(self):
        self.assertEqual(self.check('''
            // .glassEffect(.regular.interactive()).clipped()
            let example = "label.openCodeGlass(in: .circle).buttonStyle(.glass)"
            /* outer /* .glassEffect(.regular.interactive()) */ .clipped() */
            label.openCodeGlass(in: .circle, interactive: true)
            other.clipShape(.capsule)
        '''), [])

    def test_small_targets_fail(self):
        self.assertEqual(len(self.check("label.openCodeTapTarget(minSize: 34)")), 1)
        self.assertEqual(self.check("label.openCodeTapTarget(minSize: 44)"), [])

    def test_reserved_fingerprint_does_not_allow_a_second_violation(self):
        source = "label.frame(minHeight: 52).openCodeGlass(in: .rect(cornerRadius: 28), interactive: true)"
        path = "OpenCode/Session/ComposerViews.swift"
        self.assertEqual(self.check(source, path), [])
        self.assertEqual(len(self.check(source + "\n" + source, path)), 1)
        self.assertEqual(len(self.check(source)), 1)


if __name__ == "__main__":
    unittest.main()
