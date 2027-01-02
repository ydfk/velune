.PHONY: release release-dry release-ios release-mac ios-install ios-ota
# 旧简写默认只预览，正式分发需显式传入渠道。
release:
	@./scripts/release $(PLATFORM) $(CHANNEL) $(ARGS)

release-dry:
	@for platform in ios macos; do for channel in test private public; do ./scripts/release $$platform $$channel --plan || exit 1; done; done

release-ios:
	@./scripts/release ios $(or $(CHANNEL),public) $(if $(CHANNEL),,--plan) $(ARGS)

release-mac:
	@./scripts/release macos $(or $(CHANNEL),public) $(if $(CHANNEL),,--plan) $(ARGS)

ios-install:
	@./scripts/install-ios-device.sh $(ARGS)

ios-ota:
	@./scripts/release ios private --build-only
