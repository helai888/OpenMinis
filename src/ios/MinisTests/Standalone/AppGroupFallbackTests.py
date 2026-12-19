#!/usr/bin/env python3
"""Static guards for the startup App Group fallback and prompt repair."""
from pathlib import Path
import plistlib

ROOT = Path(__file__).resolve().parents[2]
request = (ROOT / "Agent/Chat/AIChatViewModel+RequestBudget.swift").read_text()
app = (ROOT / "MinisApp.swift").read_text()
prompt = (ROOT / "Agent/Chat/AIChatViewModel+SystemPrompt.swift").read_text()
watcher = (ROOT / "FileProvider/AppGroupChangeWatcher.swift").read_text()

# The crash path must not force-unwrap either helper or the direct migration call.
assert "appGroupContainer(SharedContainerStore.appGroupID)!" not in request
assert 'containerURL(forSecurityApplicationGroupIdentifier: "group.com.openminis.app")!' not in app
assert "minisAppGroupFallbackContainerRoot" in request
assert "appGroupContainerResolution" in request
assert "hasSharedAppGroupContainer" in request
assert "using app-private fallback" in request
assert "FileProvider/share extension access is unavailable" in request

# A missing entitlement disables cross-process features rather than pretending
# the private fallback is visible to the appex, and a corrected install can
# recover data written during the broken-signature run.
assert "guard AIChatViewModel.hasSharedAppGroupContainer else" in app
assert "registration skipped: signed App Group container is unavailable" in app
assert "fallbackProviderRoot" in app
assert '"fallback/config→AppGroup/config"' in app
assert "Self.migrateSharedDirToAppGroup()\n        SoulStore.refreshCache(source: \"init\")" in app
assert "guard AIChatViewModel.hasSharedAppGroupContainer else" in watcher

# The accidental conditional compilation wrapper would break the string-built
# prompt on non-iOS targets and was explicitly removed.
assert "#if" not in prompt and "#endif" not in prompt
assert '+ "Native dylib compiler' in prompt
assert '+ "minis-open <url-or-path>' in prompt
assert 'artifact.\\n"\n            + "minis-open' in prompt

# The real targets still declare the same group; fallback is only for a
# mis-signed installation and never replaces the entitlement requirement.
for rel in ["Minis.entitlements", "ShareExtension/ShareExtension.entitlements", "FileProvider/FileProvider.entitlements"]:
    data = plistlib.loads((ROOT / rel).read_bytes())
    assert "group.com.openminis.app" in data.get("com.apple.security.application-groups", [])
print("App Group force-unwrap startup guards: PASS")
print("private fallback and entitlement-aware FileProvider guards: PASS")
print("fallback-to-real-group migration guards: PASS")
print("SystemPrompt conditional-wrapper removal and concatenation: PASS")
print("This is source/static validation only; no signed-app or device claim.")
