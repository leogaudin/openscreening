.DEFAULT_GOAL := help
.PHONY: help ci page check-page project test test-relay relay build dmg site

help:       ## Show the commands
	@grep -E '^[a-z-]+: .*##' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/' | expand -t 12

ci: check-page test-relay test build ## Everything GitHub checks

page:       ## Put the player page together from web/
	@python3 web/build.py

check-page: page ## Fail if the player page was not rebuilt after a change
	@git diff --exit-code --stat -- Sources/ScreeningKit/Resources/player.html relay/src/player.html

project:    ## Generate the Xcode project (needs XcodeGen)
	@cd App && xcodegen generate --quiet

test:       ## Run the tests
	@swift test

test-relay: ## Test the relay (needs Node 24)
	@cd relay && npm ci --silent && npm test

relay:      ## Run a relay on this Mac, at http://localhost:8080
	@cd relay && npm ci --silent && npm start

build: project ## Build the app
	@cd App && xcodebuild build -project OpenScreening.xcodeproj -scheme OpenScreening -configuration Release \
	 -destination 'generic/platform=macOS' -derivedDataPath Build CODE_SIGNING_ALLOWED=NO -quiet

dmg:        ## Make the disk image for the website, see scripts/dmg.sh (needs uv)
	@scripts/dmg.sh $(if $(IDENTITY),"$(IDENTITY)" $(NOTARY))

site:       ## Put a draft of the website together, see site/build.py (needs uv)
	@uv run --quiet site/build.py --draft
