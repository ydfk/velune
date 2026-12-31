.PHONY: release release-mac release-ios release-dry release-bump release-mac-bump release-ios-bump ios-install ios-ota

# 可选参数：
#   V=0.1.2      指定版本号（不传则自动使用本地最新 macos-v* / ios-v* 标签）
#   BUMP=1       自动在最新 tag 上递增 patch 版本号（也可传 BUMP=minor 或 BUMP=major）
#   ARGS=...     追加传给 scripts/publish-local-release.sh 的选项（如 --skip-notarize）

BUMP_FLAG := $(if $(filter 1 true yes,$(BUMP)),--bump,$(if $(BUMP),--bump $(BUMP),))

release:
	@./scripts/publish-local-release.sh all $(V) $(BUMP_FLAG) $(ARGS)

release-mac:
	@./scripts/publish-local-release.sh macos $(V) $(BUMP_FLAG) $(ARGS)

release-ios:
	@./scripts/publish-local-release.sh ios $(V) $(BUMP_FLAG) $(ARGS)

release-bump:
	@./scripts/publish-local-release.sh all --bump $(ARGS)

release-mac-bump:
	@./scripts/publish-local-release.sh macos --bump $(ARGS)

release-ios-bump:
	@./scripts/publish-local-release.sh ios --bump $(ARGS)

release-dry:
	@./scripts/publish-local-release.sh all $(V) $(BUMP_FLAG) --dry-run $(ARGS)

ios-install:
	@./scripts/install-ios-device.sh $(ARGS)

ios-ota:
	@./scripts/release-ios-ota.sh $(ARGS)
