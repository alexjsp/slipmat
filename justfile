default:
  @just --list

install:
  pnpm install

# Run server and UI natively. Preferred over Docker for development: SSDP
# discovery and UPnP callbacks need real host networking.
[no-exit-message]
dev: install
  pnpm --filter @slipmat/shared build
  pnpm -r --parallel dev

[no-exit-message]
server:
  pnpm --filter @slipmat/server dev

[no-exit-message]
web:
  pnpm --filter @slipmat/web dev

build:
  pnpm --filter @slipmat/shared build
  pnpm --filter @slipmat/server build
  pnpm --filter @slipmat/web build
  # The server serves the SPA from its own `public/`, which the Dockerfile
  # populates. Locally nothing did, so a stale copy could sit there for hours
  # serving a UI that no longer matched the source — including, memorably, the
  # old app name after a rename.
  rm -rf packages/server/public
  cp -R packages/web/dist packages/server/public

# Tests run against the fake Sonos layer only — never a real household.
test:
  pnpm -r test

typecheck:
  pnpm -r typecheck

lint:
  pnpm exec biome check .

format:
  pnpm exec biome check --write .

check: lint typecheck test

# Screenshot the UI against the fake household (no real speakers touched).
screenshot route="/" output="screenshot.png" width="430" height="900":
  ./scripts/screenshot {{route}} {{output}} {{width}} {{height}}

# Capture the whole UI (interactive surfaces included) via Playwright.
screenshots output="screenshots":
  ./scripts/screenshots {{output}}

docker-build:
  docker compose -f compose.local.yml build

docker-dev:
  docker compose -f compose.local.yml up --build

docker-down:
  docker compose -f compose.local.yml down

# Tag a release, which CI publishes as the `latest` image. With no version,
# offers the next major, minor or patch; also takes `patch`, `minor`, `major` or
# an exact version like 1.4.0.
release version="":
  ./scripts/release {{version}}

# Personal, gitignored recipes (deploy targets and the like) live here.
import? 'local/local.just'

# Regenerate the framed README images in docs/images from the fake household.
readme-images:
  ./scripts/screenshots screenshots
  pnpm --filter @slipmat/web exec tsx scripts/frame-screenshots.ts {{justfile_directory()}}/screenshots {{justfile_directory()}}/docs/images

# --- iOS app (ios/) ---

# Unit tests for SonosKit and SlipmatCore (fakes only, no speakers touched).
ios-test:
  cd ios/SlipmatKit && swift test

# Build the iOS app for the simulator.
ios-build device="iPhone 17":
  xcodebuild -project ios/Slipmat.xcodeproj -scheme Slipmat -destination 'platform=iOS Simulator,name={{device}}' build

# Build, install and launch the app in the simulator against the fake household.
ios-run device="iPhone 17":
  ./scripts/ios-run "{{device}}"

# Build, install and launch the Apple TV app in the simulator against the fake household.
tv-run device="Apple TV 4K (4th generation) (at 1080p)" *args:
  ./scripts/tv-run "{{device}}" {{args}}
