.PHONY: release release-mac release-ios release-dry

# 可选参数：
#   V=0.1.1   指定版本号（不传则自动使用本地最新 macos-v* / ios-v* 标签）
#   ARGS=...  追加传给 scripts/publish-local-release.sh 的选项（如 --skip-notarize）

release:
	@./scripts/publish-local-release.sh all $(V) $(ARGS)

release-mac:
	@./scripts/publish-local-release.sh macos $(V) $(ARGS)

release-ios:
	@./scripts/publish-local-release.sh ios $(V) $(ARGS)

release-dry:
	@./scripts/publish-local-release.sh all $(V) --dry-run $(ARGS)
