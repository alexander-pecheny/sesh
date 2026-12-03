udid := "466D3ACF-302A-40B8-8570-719088AF057C"
bundle_id := "me.pecheny.sesh"
derived := "build"

# The published prebuilt is macOS-only in practice; see scripts/build-ghosttykit.sh.
ghosttykit:
    ./scripts/build-ghosttykit.sh

ghosttykit-prebuilt:
    ./scripts/fetch-ghosttykit.sh

gen: ghosttykit core licenses hooks grammars
    xcodegen generate --quiet

# The tree-sitter grammars the Mac's code editor colours with, fetched into Grammars (ADR 0027).
grammars:
    uv run scripts/grammars.py

# The pre-commit hook checks that the test target still compiles on its own.
hooks:
    git config core.hooksPath .githooks

# Collects every linked crate's licence text into Resources/licenses.json.
licenses:
    uv run scripts/licenses.py

build: gen
    xcodebuild -project Sesh.xcodeproj -scheme Sesh -configuration Debug \
        -destination 'platform=iOS Simulator,id={{udid}}' \
        -derivedDataPath {{derived}} build | tail -20

run: build
    xcrun simctl install {{udid}} {{derived}}/Build/Products/Debug-iphonesimulator/Sesh.app
    xcrun simctl launch {{udid}} {{bundle_id}}

# A new worktree starts without vendor/rmosh, which the core links.
core:
    git submodule update --init --recursive
    ./scripts/build-core.sh

# The built-in agent files as the app reads them, into Resources/agents.json.
agents:
    cd core && SESH_AGENTS=/nonexistent cargo run -q -p sesh-transcript -- agents | uv run python -c "import json, sys; print(json.dumps(json.load(sys.stdin)['agents'], indent=2, ensure_ascii=False))" > ../Resources/agents.json

# sesh-transcript for each Host platform, into build/helpers.
helpers:
    ./scripts/build-helpers.sh

# Publish the helpers as a GitHub release and pin them in Resources/helpers.json.
helpers-release:
    ./scripts/release-helpers.sh

# Publish rmosh's mosh-server the same way, pinned in Resources/mosh-server.json.
mosh-release:
    ./scripts/release-mosh-server.sh

# Publish sesh-mux the same way, pinned in Resources/sesh-mux.json.
mux-release:
    ./scripts/release-mux.sh

# Render every app-icon variant to build/icons; `just icon NAME` installs one.
icons:
    uv run scripts/appicon.py --sheet

icon name:
    uv run scripts/appicon.py --install {{name}}

core-test:
    cd core && cargo test

# sesh-mux's tests on Linux, in a container, since some build only there.
mux-linux-test *args:
    ./scripts/mux-linux-test.sh {{args}}

sshd:
    ./scripts/local-sshd.sh

sshd-stop:
    ./scripts/local-sshd.sh stop

e2e: build
    uv run scripts/e2e.py

# Build, sign and install on the paired iPhone (see scripts/install-device.sh).
device:
    ./scripts/install-device.sh

# Debug Mac app playing FILE as a reply streaming in, over and over, with no Host.
stream file="scripts/stream-sample.md": grammars
    xcodegen generate --quiet
    xcodebuild -project Sesh.xcodeproj -scheme SeshMac -configuration Debug \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath build/mac build | grep -E "error:|BUILD"
    open -n "build/mac/Build/Products/Debug/Sesh Dev.app" --args -stream "$(realpath {{file}})"

# The same on the simulator.
stream-phone file="scripts/stream-sample.md": build
    xcrun simctl install {{udid}} {{derived}}/Build/Products/Debug-iphonesimulator/Sesh.app
    xcrun simctl terminate {{udid}} {{bundle_id}} || true
    xcrun simctl launch {{udid}} {{bundle_id}} -stream "$(realpath {{file}})"

# Build Release from a commit on main and install it over /Applications/Sesh.app, quitting and
# reopening a running one.
mac:
    ./scripts/install-mac.sh

# Publish docs/site to sesh.pecheny.me, served by Caddy on vps2day-ee.
site:
    rsync -av --delete docs/site/ vps2day-ee:/home/ap/sesh_site/

# Archive and upload a build to TestFlight (see scripts/testflight.sh).
testflight:
    ./scripts/testflight.sh

# Move a Vault to the Host of that ssh alias with the installed Mac app (ADR 0024); SESH_APP names another build.
vault-move vault host:
    app="${SESH_APP:-/Applications/Sesh.app}"; "$app/Contents/MacOS/$(basename "$app" .app)" vault move {{vault}} --to {{host}}
