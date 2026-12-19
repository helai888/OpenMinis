#!/usr/bin/env python3
"""Idempotent optional compiler source/build-phase installer; no downloads.
SPDX-License-Identifier: GPL-3.0-or-later
"""
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
PROJECT = ROOT / 'src/ios/Minis.xcodeproj/project.pbxproj'
PREFIX = '4E43504C000000000000'

def oid(index):
    return PREFIX + format(index, '04X')


def parse_project(text):
    """Small OpenStep parser used to validate graph, not reserialize project."""
    pattern = r'\s+|/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"|[{}()=;,]|[^\s{}()=;,]+'
    tokens = [t for t in re.findall(pattern, text, re.S)
              if not t.isspace() and not t.startswith(('/*', '//'))]
    index = 0
    def parse():
        nonlocal index
        t = tokens[index]
        index += 1
        if t == '{':
            result = {}
            while tokens[index] != '}':
                key = parse()
                if tokens[index] != '=':
                    raise ValueError('Expected = after ' + str(key))
                index += 1
                if key in result:
                    raise ValueError('Duplicate OpenStep key: ' + key)
                result[key] = parse()
                if tokens[index] != ';':
                    raise ValueError('Expected semicolon after ' + str(key))
                index += 1
            index += 1
            return result
        if t == '(':
            result = []
            while tokens[index] != ')':
                result.append(parse())
                if tokens[index] == ',':
                    index += 1
            index += 1
            return result
        return json.loads(t) if t.startswith('"') else t
    data = parse()
    if index != len(tokens):
        raise ValueError('Trailing OpenStep tokens')
    return data


def object_span(text, identifier):
    match = re.search(r'^\t\t' + re.escape(identifier) + r' /\*[^\n]+\*/ = \{', text, re.M)
    if not match:
        raise ValueError('Object not found: ' + identifier)
    # All objects edited here use multiline format with this exact closing line.
    end = text.index('\n\t\t};', match.end()) + len('\n\t\t};')
    return match.start(), end


def insert_list(text, identifier, key, entries):
    start, end = object_span(text, identifier)
    block = text[start:end]
    anchor = '\t\t\t' + key + ' = (\n'
    if anchor not in block:
        raise ValueError('Missing list ' + key + ' in ' + identifier)
    block = block.replace(anchor, anchor + ''.join('\t\t\t\t' + e + ',\n' for e in entries), 1)
    return text[:start] + block + text[end:]


def configure_native_tls(text):
    """Migrate existing integrations too; keep optional settings app-target-only."""
    objects = parse_project(text)['objects']
    configurations = objects[objects['E51000040']['buildConfigurationList']]['buildConfigurations']
    for config in configurations:
        start, end = object_span(text, config)
        block = text[start:end]
        # Replace only our generated settings/entries, preserving project flags.
        block = re.sub(r'^\t{4}"?MINIS_NATIVE_COMPILER_[^\n]*;\n', '', block, flags=re.M)
        block = re.sub(r'^\t{5}"\$\(MINIS_NATIVE_COMPILER_(?:CPP_DEFINITION|FRAMEWORK_DIR|LINK_FLAGS)\)",\n', '', block, flags=re.M)
        settings = '''\t\t\t\tMINIS_NATIVE_COMPILER_ENABLED = NO;
\t\t\t\tMINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT = "$(SRCROOT)/../../build/native-compiler/toolchain";
\t\t\t\tMINIS_NATIVE_COMPILER_SDK_16_4_ROOT = "";
\t\t\t\tMINIS_NATIVE_COMPILER_SDK_26_0_ROOT = "";
\t\t\t\tMINIS_NATIVE_COMPILER_ACTIVE = NO;
\t\t\t\t"MINIS_NATIVE_COMPILER_ACTIVE[sdk=iphoneos*][arch=arm64]" = "$(MINIS_NATIVE_COMPILER_ENABLED)";
\t\t\t\tMINIS_NATIVE_COMPILER_CPP_NO = 0;
\t\t\t\tMINIS_NATIVE_COMPILER_CPP_YES = 1;
\t\t\t\tMINIS_NATIVE_COMPILER_CPP_DEFINITION = "MINIS_NATIVE_COMPILER_ENABLED=$(MINIS_NATIVE_COMPILER_CPP_$(MINIS_NATIVE_COMPILER_ACTIVE))";
\t\t\t\tMINIS_NATIVE_COMPILER_FRAMEWORK_DIR = "$(MINIS_NATIVE_COMPILER_FRAMEWORK_DIR_$(MINIS_NATIVE_COMPILER_ACTIVE))";
\t\t\t\tMINIS_NATIVE_COMPILER_FRAMEWORK_DIR_NO = "";
\t\t\t\tMINIS_NATIVE_COMPILER_FRAMEWORK_DIR_YES = "$(MINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT)/Vendor/ios_system.xcframework/ios-arm64";
\t\t\t\tMINIS_NATIVE_COMPILER_LINK_FLAGS = "$(MINIS_NATIVE_COMPILER_LINK_FLAGS_$(MINIS_NATIVE_COMPILER_ACTIVE))";
\t\t\t\tMINIS_NATIVE_COMPILER_LINK_FLAGS_NO = "";
\t\t\t\tMINIS_NATIVE_COMPILER_LINK_FLAGS_YES = "-framework ios_system";
'''
        for key, value in [('GCC_PREPROCESSOR_DEFINITIONS', 'CPP_DEFINITION'),
                           ('FRAMEWORK_SEARCH_PATHS', 'FRAMEWORK_DIR'),
                           ('OTHER_LDFLAGS', 'LINK_FLAGS')]:
            anchor = '\t\t\t\t' + key + ' = (\n'
            entry = '\t\t\t\t\t"$(MINIS_NATIVE_COMPILER_' + value + ')",\n'
            if anchor in block:
                block = block.replace(anchor, anchor + entry, 1)
            elif re.search(r'^\t{4}' + key + r'\s*=', block, re.M):
                raise ValueError('Expected array build setting: ' + key)
            else:
                block = block.replace('\t\t\tbuildSettings = {\n', '\t\t\tbuildSettings = {\n' + anchor + entry + '\t\t\t\t\t"$(inherited)",\n\t\t\t\t);\n', 1)
        block = block.replace('\t\t\tbuildSettings = {\n', '\t\t\tbuildSettings = {\n' + settings, 1)
        text = text[:start] + block + text[end:]
    parse_project(text)
    return text


def configure_native_logos(text):
    """Add opt-in Logos compile/link settings to the Minis app target only."""
    objects = parse_project(text)['objects']
    configurations = objects[objects['E51000040']['buildConfigurationList']]['buildConfigurations']
    for config in configurations:
        start, end = object_span(text, config)
        block = text[start:end]
        block = re.sub(r'^\t{4}"?MINIS_NATIVE_LOGOS_[^\n]*;\n', '', block, flags=re.M)
        block = re.sub(r'^\t{5}"\$\(MINIS_NATIVE_LOGOS_(?:CPP_DEFINITION|FRAMEWORK_DIR|LINK_FLAGS)\)",\n', '', block, flags=re.M)
        settings = '''\t\t\t\tMINIS_NATIVE_LOGOS_ENABLED = NO;
\t\t\t\tMINIS_NATIVE_LOGOS_ACTIVE = NO;
\t\t\t\t"MINIS_NATIVE_LOGOS_ACTIVE[sdk=iphoneos*][arch=arm64]" = "$(MINIS_NATIVE_LOGOS_ENABLED)";
\t\t\t\tMINIS_NATIVE_LOGOS_CPP_NO = 0;
\t\t\t\tMINIS_NATIVE_LOGOS_CPP_YES = 1;
\t\t\t\tMINIS_NATIVE_LOGOS_CPP_DEFINITION = "MINIS_NATIVE_LOGOS_ENABLED=$(MINIS_NATIVE_LOGOS_CPP_$(MINIS_NATIVE_LOGOS_ACTIVE))";
\t\t\t\tMINIS_NATIVE_LOGOS_FRAMEWORK_DIR = "$(MINIS_NATIVE_LOGOS_FRAMEWORK_DIR_$(MINIS_NATIVE_LOGOS_ACTIVE))";
\t\t\t\tMINIS_NATIVE_LOGOS_FRAMEWORK_DIR_NO = "";
\t\t\t\tMINIS_NATIVE_LOGOS_FRAMEWORK_DIR_YES = "$(MINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT)/Vendor/perl.xcframework/ios-arm64";
\t\t\t\tMINIS_NATIVE_LOGOS_LINK_FLAGS = "$(MINIS_NATIVE_LOGOS_LINK_FLAGS_$(MINIS_NATIVE_LOGOS_ACTIVE))";
\t\t\t\tMINIS_NATIVE_LOGOS_LINK_FLAGS_NO = "";
\t\t\t\tMINIS_NATIVE_LOGOS_LINK_FLAGS_YES = "-framework perl";
'''
        for key, value in [('GCC_PREPROCESSOR_DEFINITIONS', 'CPP_DEFINITION'),
                           ('FRAMEWORK_SEARCH_PATHS', 'FRAMEWORK_DIR'),
                           ('OTHER_LDFLAGS', 'LINK_FLAGS')]:
            anchor = '\t\t\t\t' + key + ' = (\n'
            entry = '\t\t\t\t\t"$(MINIS_NATIVE_LOGOS_' + value + ')",\n'
            if anchor not in block:
                raise ValueError('Missing array build setting for Logos: ' + key)
            block = block.replace(anchor, anchor + entry, 1)
        block = block.replace('\t\t\tbuildSettings = {\n',
                              '\t\t\tbuildSettings = {\n' + settings, 1)
        text = text[:start] + block + text[end:]
    parse_project(text)
    return text


def ensure_logos_source_graph(text):
    """Upgrade an already-installed graph with the optional Logos API source."""
    specs = [
        (16, 'NativeCompiler/Logos/MNCLogosPreprocessor.h', 'sourcecode.c.h', False),
        (17, 'NativeCompiler/Logos/MNCLogosPreprocessor.m', 'sourcecode.c.objc', True),
    ]
    ids = [oid(i) for i, _, _, _ in specs]
    build_id = oid(37)
    objects = parse_project(text)['objects']
    present = [identifier in objects for identifier in ids + [build_id]]
    if all(present):
        return text
    if any(present):
        raise ValueError('Partial Logos PBX graph exists; repair project references first')
    refs, builds, group_entries = [], [], []
    for (index, path, kind, compile_source), ref in zip(specs, ids):
        if not (ROOT / 'src/ios' / path).is_file():
            raise ValueError('Source not yet available: ' + path)
        name = Path(path).name
        refs.append(f'\t\t{ref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {kind}; name = {name}; path = {path}; sourceTree = SOURCE_ROOT; }};\n')
        group_entries.append(f'{ref} /* {name} */')
        if compile_source:
            builds.append(f'\t\t{build_id} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */; }};\n')
    for section, block in [('PBXFileReference', ''.join(refs)),
                           ('PBXBuildFile', ''.join(builds))]:
        anchor = '/* Begin ' + section + ' section */\n'
        if text.count(anchor) != 1:
            raise ValueError('Missing or ambiguous PBX section ' + section)
        text = text.replace(anchor, anchor + block, 1)
    text = insert_list(text, oid(1), 'children', group_entries)
    text = insert_list(text, 'E51000041', 'files', [f'{build_id} /* MNCLogosPreprocessor.m in Sources */'])
    parse_project(text)
    return text




def ensure_package_source_graph(text):
    """Upgrade an existing compiler graph with the in-process Deb builder.

    Fixed IDs are deliberately separate from the original compiler/Logos IDs so
    running the installer repeatedly cannot duplicate or silently rebind a
    package source. A partial graph is an error rather than an overwrite.
    """
    specs = [
        (18, 'NativeCompiler/Package/MNCDebPackage.h', 'sourcecode.c.h', False),
        (19, 'NativeCompiler/Package/MNCDebPackage.m', 'sourcecode.c.objc', True),
    ]
    ref_ids = [oid(index) for index, _, _, _ in specs]
    build_id = oid(39)
    objects = parse_project(text)['objects']
    present = [identifier in objects for identifier in ref_ids + [build_id]]
    if all(present):
        expected = {
            ref_ids[0]: 'NativeCompiler/Package/MNCDebPackage.h',
            ref_ids[1]: 'NativeCompiler/Package/MNCDebPackage.m',
        }
        for identifier, path in expected.items():
            if objects[identifier].get('path') != path:
                raise ValueError('Existing package PBX reference has an unexpected path')
        build = objects[build_id]
        if build.get('fileRef') != ref_ids[1]:
            raise ValueError('Existing package build file has an unexpected file reference')
        phase = objects['E51000041']
        if phase.get('files', []).count(build_id) != 1:
            raise ValueError('Existing package source phase is not idempotent')
        return text
    if any(present):
        raise ValueError('Partial MNCDebPackage PBX graph exists; repair project references first')
    refs, builds = [], []
    for index, path, kind, compile_source in specs:
        if not (ROOT / 'src/ios' / path).is_file():
            raise ValueError('Source not yet available: ' + path)
        filename = Path(path).name
        ref = oid(index)
        refs.append(f'\t\t{ref} /* {filename} */ = {{isa = PBXFileReference; lastKnownFileType = {kind}; name = {filename}; path = {path}; sourceTree = SOURCE_ROOT; }};\n')
        if compile_source:
            builds.append(f'\t\t{build_id} /* {filename} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {filename} */; }};\n')
    for section, block in [('PBXFileReference', ''.join(refs)),
                           ('PBXBuildFile', ''.join(builds))]:
        anchor = '/* Begin ' + section + ' section */\n'
        if text.count(anchor) != 1:
            raise ValueError('Missing or ambiguous PBX section ' + section)
        text = text.replace(anchor, anchor + block, 1)
    text = insert_list(text, oid(1), 'children', [f'{ref_ids[0]} /* MNCDebPackage.h */', f'{ref_ids[1]} /* MNCDebPackage.m */'])
    text = insert_list(text, 'E51000041', 'files', [f'{build_id} /* MNCDebPackage.m in Sources */'])
    parse_project(text)
    return text


def install(text):
    if oid(1) in text:
        text = ensure_logos_source_graph(text)
        text = ensure_package_source_graph(text)
        return configure_native_logos(configure_native_tls(text))
    data = parse_project(text)
    objects = data['objects']
    target = objects['E51000040']
    configurations = objects[target['buildConfigurationList']]['buildConfigurations']
    source_specs = [
        ('NativeCompiler/MinisNativeCompiler.h', 'sourcecode.c.h', False),
        ('NativeCompiler/MinisNativeCompiler.m', 'sourcecode.c.objc', True),
        ('NativeCompiler/MNCToolchain.m', 'sourcecode.c.objc', True),
        ('NativeOffloads/CompilerOffload.h', 'sourcecode.c.h', False),
        ('NativeOffloads/CompilerOffload.m', 'sourcecode.c.objc', True),
        ('NativeOffloads/CompilerOffloadBridge.swift', 'sourcecode.swift', True),
        ('NativeCompiler/Logos/MNCLogosPreprocessor.h', 'sourcecode.c.h', False),
        ('NativeCompiler/Logos/MNCLogosPreprocessor.m', 'sourcecode.c.objc', True),
    ]
    refs, builds, engine_refs, offload_refs, source_entries = [], [], [], [], []
    for index, (path, kind, compile_source) in enumerate(source_specs, 10):
        if not (ROOT / 'src/ios' / path).is_file():
            raise ValueError('Source not yet available: ' + path)
        filename = Path(path).name
        ref = oid(index)
        refs.append(f'\t\t{ref} /* {filename} */ = {{isa = PBXFileReference; lastKnownFileType = {kind}; name = {filename}; path = {path}; sourceTree = SOURCE_ROOT; }};\n')
        (engine_refs if path.startswith('NativeCompiler/') else offload_refs).append(f'{ref} /* {filename} */')
        if compile_source:
            build = oid(index + 20)
            builds.append(f'\t\t{build} /* {filename} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {filename} */; }};\n')
            source_entries.append(f'{build} /* {filename} in Sources */')
    additions = {'PBXFileReference': ''.join(refs), 'PBXBuildFile': ''.join(builds)}
    additions['PBXGroup'] = f'\t\t{oid(1)} /* NativeCompiler */ = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n' + ''.join('\t\t\t\t' + r + ',\n' for r in engine_refs) + '\t\t\t);\n\t\t\tname = NativeCompiler;\n\t\t\tsourceTree = "<group>";\n\t\t};\n'
    script = ('set -eu\nSCRIPT="$SRCROOT/../../scripts/native-compiler/xcode-phase.sh"\n'
              '/bin/sh "$SCRIPT"\n')
    additions['PBXShellScriptBuildPhase'] = f'\t\t{oid(2)} /* Bundle Optional Native Compiler */ = {{\n\t\t\tisa = PBXShellScriptBuildPhase;\n\t\t\talwaysOutOfDate = 1;\n\t\t\tbuildActionMask = 2147483647;\n\t\t\tfiles = ();\n\t\t\tinputPaths = ();\n\t\t\toutputPaths = ();\n\t\t\tname = "Bundle Optional Native Compiler";\n\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t\tshellPath = /bin/sh;\n\t\t\tshellScript = ' + json.dumps(script) + ';\n\t\t};\n'
    for section, block in additions.items():
        anchor = '/* Begin ' + section + ' section */\n'
        if text.count(anchor) != 1:
            raise ValueError('Missing or ambiguous PBX section ' + section)
        text = text.replace(anchor, anchor + block, 1)
    text = insert_list(text, 'E51000031', 'children', [f'{oid(1)} /* NativeCompiler */'])
    text = insert_list(text, 'E5L000030', 'children', offload_refs)
    text = insert_list(text, 'E51000041', 'files', source_entries)
    # After existing embed phases and before final Xcode app signing.
    start, end = object_span(text, 'E51000040')
    block = text[start:end]
    anchor = '\t\t\t\tE54000AE0 /* Strip Third-Party VAD Framework Symbols */,\n'
    block = block.replace(anchor, anchor + f'\t\t\t\t{oid(2)} /* Bundle Optional Native Compiler */,\n', 1)
    text = text[:start] + block + text[end:]
    # ios_system's thread-local FILE streams require the pinned native header
    # and direct TLS linkage. LLVM/clang/lld entry points remain dlopen/dlsym.
    text = configure_native_logos(configure_native_tls(text))
    return ensure_package_source_graph(text)


if __name__ == '__main__':
    before = PROJECT.read_text()
    after = install(before)
    if after != before:
        PROJECT.write_text(after)
        print('Installed optional compiler graph (default disabled).')
    else:
        print('Optional compiler graph already installed.')
