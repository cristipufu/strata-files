from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / "Resources"
INFO = plistlib.loads((RESOURCES / "Info.plist").read_bytes())


class ScriptingTests(unittest.TestCase):
    def test_dictionary_codes_match_the_events_and_records(self):
        self.assertIs(INFO["NSAppleScriptEnabled"], True)
        dictionary = ET.parse(RESOURCES / INFO["OSAScriptingDefinition"])
        suite = dictionary.find("suite")
        self.assertEqual(dictionary.getroot().get("title"), INFO["CFBundleDisplayName"])
        self.assertEqual(suite.get("name"), INFO["CFBundleDisplayName"])
        self.assertEqual(suite.get("code"), "StFl")
        commands = {entry.get("name"): entry.get("code") for entry in suite.findall("command")}
        self.assertEqual(commands, {"front pane": "StFlFrPn", "list browser windows": "StFlLsBW",
                                    "open path": "StFlOpPa", "reveal path": "StFlRvPa"})
        for name in ("open path", "reveal path"):
            command = suite.find(f"command[@name='{name}']")
            option = command.find("parameter[@name='new window']")
            self.assertEqual((option.get("code"), option.get("type"), option.get("optional")), ("NwWn", "boolean", "yes"))
        window = suite.find("record-type[@name='browser window']")
        properties = {entry.get("name"): entry.get("code") for entry in window.findall("property")}
        self.assertEqual(properties, {"window id": "WnID", "name": "pnam", "bounds": "pbnd", "minimized": "pmnd",
                                      "active pane index": "AcIx", "panes": "PnLs"})
        self.assertEqual(window.find("property[@name='name']").get("type"), "text")
        self.assertEqual(window.find("property[@name='minimized']").get("type"), "boolean")
        bounds = window.find("property[@name='bounds']/type")
        self.assertEqual((bounds.get("type"), bounds.get("list")), ("integer", "yes"))
        pane = suite.find("record-type[@name='browser pane']")
        self.assertEqual({entry.get("name"): entry.get("code") for entry in pane.findall("property")},
                         {"folder path": "FlPa", "selected paths": "SlPs"})

    @unittest.skipUnless(sys.platform == "darwin", "Uses macOS scripting tools")
    def test_examples_compile_with_the_bundled_vocabulary(self):
        # A fresh, inert bundle keeps osacompile away from any installed copy and Launch Services' cached terminology.
        with tempfile.TemporaryDirectory() as folder:
            bundle = Path(folder) / "ScriptingExample.app"
            contents = bundle / "Contents"
            resources = contents / "Resources"
            resources.mkdir(parents=True)
            dictionary = INFO["OSAScriptingDefinition"]
            shutil.copyfile(RESOURCES / dictionary, resources / dictionary)
            info = {key: INFO[key] for key in ("CFBundlePackageType", "CFBundleVersion", "NSPrincipalClass",
                                               "NSAppleScriptEnabled", "OSAScriptingDefinition")}
            info.update(CFBundleName="ScriptingExample", CFBundleExecutable="ScriptingExample",
                        CFBundleIdentifier=f"dev.strata.example.{uuid.uuid4()}")
            (contents / "Info.plist").write_bytes(plistlib.dumps(info))
            subprocess.run(["xmllint", "--noout", "--dtdvalid", "/System/Library/DTDs/sdef.dtd",
                            resources / dictionary], check=True)
            exported = subprocess.check_output(["sdef", bundle])
            self.assertEqual(ET.fromstring(exported).find("suite").get("code"), "StFl")
            guide = (ROOT / "docs" / "opening-from-other-apps.md").read_text(encoding="utf-8")
            examples = re.findall(r"```applescript\n(.*?)```", guide, re.S)
            self.assertGreaterEqual(len(examples), 3)
            for index, example in enumerate(examples):
                with self.subTest(example=example):
                    target = f'tell application id "{INFO["CFBundleIdentifier"]}"'
                    self.assertIn(target, example)
                    body = example.replace(target, "tell current application")
                    script = f'using terms from application "{bundle}"\n{body}\nend using terms from'
                    subprocess.run(["osacompile", "-o", Path(folder) / f"example{index}.scpt", "-e", script], check=True)
