#!/usr/bin/env python3
"""Static checks for the local compiler edition workflow and safe plugin fixture."""
import json
import plistlib
from pathlib import Path

root = Path(__file__).resolve().parents[2]
fixture = root / "fixtures/native-compiler/plugin-demo"
config = json.loads((fixture / "MobileCompiler.json").read_text())
assert config["productName"] == "MinisCompilerDemo"
assert config["sdkVersion"] == "16.4" and config["deploymentTarget"] == "15.0"
assert config["cpuArchitecture"] == "arm64" and config["exportDylib"] is True
assert config["package"] is True
assert config["packageSchemes"] == ["rootless", "rootful", "roothide"]
assert config["logosGenerator"] == "internal"
assert len(config["sources"]) == len(set(config["sources"])) > 0
assert set(config["sources"]) == {"Tweak.xm", "DemoTarget.m"}
assert all((fixture / source).is_file() for source in config["sources"])
filter_data = plistlib.loads((fixture / "filter.plist").read_bytes())
assert filter_data["Filter"]["Bundles"] == ["com.example.MinisCompilerDemo"]
assert "@interface MCDemoTarget" in (fixture / "DemoTarget.m").read_text()
assert "%hook MCDemoTarget" in (fixture / "Tweak.xm").read_text()
layout_root = fixture / "layout"
layout_files = {p.relative_to(layout_root).as_posix() for p in layout_root.rglob("*") if p.is_file()}
destinations = set(layout_files)
for mapping in config.get("resources", []):
    assert set(mapping) == {"source", "destination"}
    assert (fixture / mapping["source"]).is_file()
    assert mapping["destination"] not in destinations
    destinations.add(mapping["destination"])
assert "Library/Application Support/MinisCompilerDemo/info.txt" in layout_files
assert "Library/Application Support/MinisCompilerDemo/Resources/mapped-note.txt" in destinations
prompt = (root / "src/ios/Agent/Chat/AIChatViewModel+SystemPrompt.swift").read_text()
workflow = (root / "docs/NATIVE_COMPILER_AGENT_WORKFLOW.md").read_text()
assert "minis-compiler status" in prompt and "minis-compiler build --project" in prompt
assert "do NOT fall back to Dylix Remote/MCP" in prompt
assert "bypass" in workflow and "SHA-256" in workflow and "Do not load, run, install, or inject" in workflow
print("compiler edition agent prompt: PASS")
print("plugin fixture sources/filter/resources: PASS")
print("arm64/SDK16.4/three-scheme Logos package manifest: PASS")
print("This validates inputs only; no compilation is claimed.")
