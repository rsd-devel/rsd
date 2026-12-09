# 各テストの Makefile は取得元の EXTERNAL_URL と、使用するコミットの完全な ID を
# EXTERNAL_REVISION に指定してこのファイルを include する。配置先はテストごとに変更できる。
EXTERNAL_DIR ?= External

# fetch はソースがないときだけ取得する。配置先と同じ親ディレクトリで checkout を
# 完了してから移動するため、中断後も同じコマンドで再試行できる。
# check-source はローカルの確認だけを行う。fetch も取得済みなら同じ確認を行い、
# 指定コミットと異なる場合や追跡対象に編集がある場合は、作業内容を保ったまま停止する。
.PHONY: fetch check-source
fetch check-source:
	@set -eu; \
	dir="$(EXTERNAL_DIR)"; \
	if test "$@" = fetch && ! test -e "$$dir" && ! test -L "$$dir"; then \
		mkdir -p "$(dir $(EXTERNAL_DIR))"; \
		tmp=$$(mktemp -d "$$dir.tmp.XXXXXX"); \
		trap 'rm -rf -- "$$tmp"' EXIT; \
		trap 'exit 1' HUP INT TERM; \
		git init -q "$$tmp"; \
		git -C "$$tmp" remote add origin "$(EXTERNAL_URL)"; \
		git -C "$$tmp" fetch --depth=1 origin "$(EXTERNAL_REVISION)"; \
		test "$$(git -C "$$tmp" rev-parse FETCH_HEAD)" = "$(EXTERNAL_REVISION)" || { echo "Expected a full commit ID for $(notdir $(CURDIR))." >&2; exit 1; }; \
		git -C "$$tmp" checkout --detach FETCH_HEAD; \
		mv -nT "$$tmp" "$$dir" || test -e "$$dir/.git"; \
	fi; \
	test -e "$$dir/.git" || { echo "Missing $(notdir $(CURDIR)) checkout at $$dir. Run make test/External/$(notdir $(CURDIR))/fetch from the repository root." >&2; exit 1; }; \
	test "$$(git -C "$$dir" rev-parse HEAD)" = "$(EXTERNAL_REVISION)" || { echo "$$dir is not at $(EXTERNAL_REVISION)." >&2; exit 1; }; \
	git -C "$$dir" diff --quiet HEAD || { echo "$$dir has local changes; preserve or revert them before building." >&2; exit 1; }
