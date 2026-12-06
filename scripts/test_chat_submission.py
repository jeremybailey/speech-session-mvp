"""Run the release composer's Send predicate and chat model against a temporary record store."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ROOT / "SpeechSessionApp/StoryLabView.swift")
    parser.add_argument("--zip-checkout", type=Path, help="Use an offline checkout of ZipArchive 2.6.0")
    options = parser.parse_args()
    source = options.source.read_text()
    start = source.index("    func reconcile(auth:")
    end = source.index("    private func recordChatFailure", start)
    send = re.search(r'\.disabled\(([^\n]+?)\)\s*\.accessibilityLabel\("Send"\)', source)
    if send is None:
        raise ValueError("Could not locate the chat Send button's disabled predicate")
    check = (ROOT / "Tests/ChatSubmissionChecks/Check.swift").read_text()
    check = check.replace("// INSERT PRODUCTION CHAT METHODS", source[start:end])
    check = check.replace("// INSERT SEND BUTTON PREDICATE", "return " + send[1])

    with tempfile.TemporaryDirectory() as directory:
        package = Path(directory)
        sources = package / "Sources"
        (sources / "Check").mkdir(parents=True)
        (sources / "Check/main.swift").write_text(check)
        for target in ["TransferZip", "SpeechSessionPersistence"]:
            (sources / target).symlink_to(ROOT / "Sources" / target)
        zip_dependency = '.package(url: "https://github.com/ZipArchive/ZipArchive.git", exact: "2.6.0")'
        if options.zip_checkout:
            import json
            zip_dependency = '.package(name: "ZipArchive", path: ' + json.dumps(str(options.zip_checkout.resolve())) + ')'
        (package / "Package.swift").write_text(f'''// swift-tools-version: 5.9
import PackageDescription
let zip = Target.Dependency.product(name: "ZipArchive", package: "ZipArchive")
let package = Package(name: "ChatSubmissionChecks", platforms: [.macOS(.v13)],
    dependencies: [{zip_dependency}],
    targets: [.target(name: "TransferZip", dependencies: [zip]),
              .target(name: "SpeechSessionPersistence", dependencies: ["TransferZip", zip]),
              .executableTarget(name: "Check", dependencies: ["SpeechSessionPersistence"])])
''')
        subprocess.run(["swift", "run", "--disable-sandbox", "--package-path", directory,
                        "--cache-path", str(package / "cache"), "Check"], check=True, timeout=300)


if __name__ == "__main__":
    main()
