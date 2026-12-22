.DEFAULT_GOAL := help
.PHONY: help ci page check-page project test build

help:       ## Show the commands
	@grep -E '^[a-z-]+: .*##' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/' | expand -t 12

ci: check-page test build ## Everything GitHub checks

page:       ## Put the player page together from web/
	@python3 web/build.py

check-page: page ## Fail if the player page was not rebuilt after a change
	@git diff --exit-code --stat -- Sources/ScreeningKit/Resources/player.html

project:    ## Generate the Xcode project (needs XcodeGen)
	@cd App && xcodegen generate --quiet

test:       ## Run the tests
	@swift test

build: project ## Build the app
	@cd App && xcodebuild build -project OpenScreening.xcodeproj -scheme OpenScreening -configuration Release \
	 -destination 'generic/platform=macOS' -derivedDataPath Build CODE_SIGNING_ALLOWED=NO -quiet
