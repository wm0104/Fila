#!/usr/bin/env python3
"""Test TrollStore inbox preparation on the host."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='fila-trollstore-tests-') as directory:
    package = Path(directory)
    sources = package / 'Tests' / 'FilaTrollStoreTests'
    sources.mkdir(parents=True)
    shutil.copy2(repo / 'Fila/Services/Installation/TrollStoreInbox.swift', sources)
    shutil.copy2(repo / 'Tests/Tasks/TrollStoreInboxTests.swift', sources)
    (package / 'Package.swift').write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FilaTrollStoreHarness",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: DEPENDENCY)],
    targets: [.testTarget(name: "FilaTrollStoreTests", dependencies: [
        .product(name: "FilaClient", package: "FilaKit"),
        .product(name: "FilaProtocol", package: "FilaKit")
    ], swiftSettings: [.swiftLanguageMode(.v5)])]
)
'''.replace('DEPENDENCY', json.dumps(str(repo / 'Packages/FilaKit'))))
    subprocess.run(['swift', 'test', '--package-path', str(package)], check=True, timeout=600)
