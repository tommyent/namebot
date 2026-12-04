#!/bin/sh
set -eu

export PATH="$HOME/.cargo/bin:$HOME/.local/share/mise/shims:$PATH"
export CARGO_HOME="$PROJECT_DIR/.build/matcher-cargo"
export CARGO_TARGET_DIR="$PROJECT_DIR/.build/matcher-target"
cd "$PROJECT_DIR"
cargo build --locked --release --manifest-path Matcher/Cargo.toml

helpers="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
mkdir -p "$helpers" "$resources"
install -m 755 "$CARGO_TARGET_DIR/release/namebot-matcher" "$helpers/namebot-matcher"
install -m 644 Matcher/LICENSE.mnamer.txt "$resources/LICENSE.mnamer.txt"
/usr/bin/python3 Matcher/acknowledgements.py "$resources/Acknowledgements.txt"
{
    printf '\n\nSparkle\n\n'
    cat LICENSE.sparkle.txt
} >> "$resources/Acknowledgements.txt"
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ]; then
    codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$helpers/namebot-matcher"
fi
