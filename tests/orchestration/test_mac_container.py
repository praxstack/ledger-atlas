from __future__ import annotations

import plistlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def test_widget_extension_has_a_discoverable_widgetkit_extension_point() -> None:
    info = plistlib.loads((ROOT / "Sources/LedgerAtlasWidget/Info.plist").read_bytes())
    assert info["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.widgetkit-extension"
    project = (ROOT / "project.yml").read_text(encoding="utf-8")
    assert "path: Sources/LedgerAtlasWidget/Info.plist" in project
    assert "INFOPLIST_KEY_NSExtension_NSExtensionPointIdentifier" not in project


def test_widget_carries_the_apps_version() -> None:
    info = plistlib.loads((ROOT / "Sources/LedgerAtlasWidget/Info.plist").read_bytes())
    assert info["CFBundleShortVersionString"] == "$(MARKETING_VERSION)"
    assert info["CFBundleVersion"] == "$(CURRENT_PROJECT_VERSION)"


def test_local_swift_package_is_relative_and_has_a_stable_group() -> None:
    project = (ROOT / "project.yml").read_text(encoding="utf-8")
    assert "path: ." in project
    assert "postGenCommand:" in project
    assert "LedgerAtlasPackage" not in project


def test_app_menu_shows_the_apps_own_name() -> None:
    info = plistlib.loads((ROOT / "Config/LedgerAtlas-Info.plist").read_bytes())
    assert info["CFBundleName"] == info["CFBundleDisplayName"] == "Ledger Atlas"
    assert info["CFBundleExecutable"] == "$(EXECUTABLE_NAME)"
    assert info["CFBundleIdentifier"] == "$(PRODUCT_BUNDLE_IDENTIFIER)"
    assert info["CFBundleShortVersionString"] == "$(MARKETING_VERSION)"
    assert info["CFBundleVersion"] == "$(CURRENT_PROJECT_VERSION)"
    # Generated keys win over the file's, and their CFBundleName is the target's name.
    for path in ("project.yml", "LedgerAtlas.xcodeproj/project.pbxproj"):
        assert "GENERATE_INFOPLIST_FILE" not in (ROOT / path).read_text(encoding="utf-8")
