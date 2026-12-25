.DEFAULT_GOAL := help
ENGINE := engine/Build/OpenScreeningEngine.xcframework
.PHONY: help ci page check-page engine project test test-engine test-relay relay cli build dmg site

help:       ## Show the commands
	@grep -E '^[a-z-]+: .*##' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/' | expand -t 12

ci: check-page test-relay test-engine test build ## Everything GitHub checks

page:       ## Put the player page together from web/
	@python3 web/build.py

check-page: page ## Fail if the player page was not rebuilt after a change
	@git diff --exit-code --stat -- engine/src/player.html relay/src/player.html

engine: $(ENGINE) ## Build the engine for the Mac app (needs Rust)

$(ENGINE): engine/Cargo.toml engine/Cargo.lock engine/include/openscreening.h engine/scripts/build-apple.sh engine/src/player.html $(wildcard engine/src/*.rs)
	@engine/scripts/build-apple.sh

project: $(ENGINE) ## Generate the Xcode project (needs XcodeGen)
	@cd App && xcodegen generate --quiet

# With one thread for all of Swift, a task that blocks its thread hangs here and not only on small Macs.
test: $(ENGINE) ## Test the Mac side
	@LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test

test-engine: ## Test the engine and the command line
	@cd engine && cargo fmt --check && cargo clippy --quiet --locked --all-targets -- -D warnings && cargo test --quiet --locked

test-relay: ## Test the relay (needs Node 24)
	@cd relay && npm ci --silent && npm test

cli:        ## Build the command line for this computer: engine/target/release/screening
	@cd engine && cargo build --release --locked

relay:      ## Run a relay on this Mac, at http://localhost:8080
	@cd relay && npm ci --silent && npm start

build: project ## Build the app
	@cd App && xcodebuild build -project OpenScreening.xcodeproj -scheme OpenScreening -configuration Release \
	 -destination 'generic/platform=macOS' -derivedDataPath Build CODE_SIGNING_ALLOWED=NO -quiet

dmg: $(ENGINE) ## Make the disk image for the website, see scripts/dmg.sh (needs uv)
	@scripts/dmg.sh $(if $(IDENTITY),"$(IDENTITY)" $(NOTARY))

site:       ## Put a draft of the website together, see site/build.py (needs uv)
	@uv run --quiet site/build.py --draft
