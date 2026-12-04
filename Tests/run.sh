#!/bin/sh
# Runs the offline matcher tests and both Swift suites, built for the app's deployment target.
set -eu
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$HOME/.local/share/mise/shims:$PATH"
export CARGO_HOME="$PWD/.build/matcher-cargo"
export CARGO_TARGET_DIR="$PWD/.build/matcher-target"
cargo test --offline --locked --manifest-path Matcher/Cargo.toml

# Builds the SwiftUI app with Sparkle, which the suites below don't compile.
xcodebuild -quiet -project Namebot.xcodeproj -scheme Namebot -configuration Debug \
    -destination "generic/platform=macOS" -derivedDataPath .build/xcode \
    -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build

mkdir -p .build/tests
for suite in NamebotRegressionTests NamebotChecks; do
    swiftc -swift-version 6 -warnings-as-errors -target "$(uname -m)-apple-macos14.0" \
        Namebot/RenameEngine.swift Namebot/RenameQueue.swift Namebot/MatcherProtocol.swift \
        Tests/MatcherFixture.swift "Tests/$suite.swift" -o ".build/tests/$suite"
    ".build/tests/$suite"
done
