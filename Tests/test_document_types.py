from pathlib import Path
import plistlib
import unittest


INFO = plistlib.loads((Path(__file__).resolve().parents[1] / "Resources" / "Info.plist").read_bytes())


class DocumentTypeTests(unittest.TestCase):
    def test_strata_files_keeps_its_identity_and_claims_only_its_new_links(self):
        self.assertEqual(INFO["CFBundleIdentifier"], "dev.strata.app")
        for key in ["CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"]:
            self.assertEqual(INFO[key], "Strata Files", key)
        self.assertEqual(INFO["CFBundleURLTypes"], [{
            "CFBundleURLName": "dev.strata.app",
            "CFBundleURLSchemes": ["stratafiles"],
        }])

    def test_strata_is_an_alternate_viewer_for_folders_and_archive_formats(self):
        types = set()
        extensions = set()
        for claim in INFO["CFBundleDocumentTypes"]:
            self.assertEqual(claim["CFBundleTypeRole"], "Viewer")
            self.assertEqual(claim["LSHandlerRank"], "Alternate")
            if "LSItemContentTypes" in claim:
                self.assertNotIn("CFBundleTypeExtensions", claim)
                types.update(claim["LSItemContentTypes"])
            else:
                extensions.update(claim["CFBundleTypeExtensions"])
        self.assertEqual(types, {
            "public.folder", "public.zip-archive", "com.rarlab.rar-archive", "org.7-zip.7-zip-archive",
            "public.tar-archive", "org.gnu.gnu-zip-tar-archive", "org.gnu.gnu-zip-archive",
            "public.tar-bzip2-archive", "public.bzip2-archive", "org.tukaani.tar-xz-archive",
            "org.tukaani.xz-archive", "public.z-archive",
        })
        self.assertEqual(extensions, {"rar", "tlz", "lz", "lzma"})

    def test_rar_is_imported_for_macs_without_a_declared_type(self):
        imported = {item["UTTypeIdentifier"]: item for item in INFO["UTImportedTypeDeclarations"]}
        rar = imported["com.rarlab.rar-archive"]
        self.assertIn("public.archive", rar["UTTypeConformsTo"])
        self.assertIn("public.data", rar["UTTypeConformsTo"])
        self.assertEqual(rar["UTTypeTagSpecification"]["public.filename-extension"], ["rar"])
