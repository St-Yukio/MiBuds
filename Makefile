# MiBuds — 开发入口。
# 所有常用动作都从这里走，不要靠猜 build.sh 的参数。
#
#   make            构建到 build/MiBuds.app
#   make check      构建后自检：产物 / README 截图 / 关键约束（CI 跑同一个脚本）
#   make install    构建并安装到 /Applications 后启动
#   make log        跟踪运行日志
#   make shot       重新渲染 README 用的四张截图
#   make icon       重绘 app 图标母版并打包成 Resources/AppIcon.icns
#   make sdp        诊断：列出 SDP 服务并逐条试开通道
#   make probe MAC=48-73-cb-29-14-e4 CH=21,24 SEC=5 MODE=send
#   make doctor     环境自检（工具链 / 签名证书 / 安装状态）
#   make clean

APP     := build/MiBuds.app
SIGN_ID ?= MiBuds Local Signer
LOG     := $(HOME)/Library/Logs/MiBuds.log

MAC  ?=
CH   ?= 28
SEC  ?= 5
MODE ?= quiet

.PHONY: all build check install log shot icon sdp probe doctor clean

all: build

build:
	./build.sh

# CI 里跑的是同一个 tools/check.sh，本地过了基本等于 CI 过了
check: build
	@bash tools/check.sh

install:
	./build.sh --install

# 图标母版由代码绘制，改样式只需调 tools/make-icon.swift 里的参数
icon:
	swift tools/make-icon.swift Resources
	./tools/make-icns.sh

# 右键菜单里的「刷新」在无头环境下没法点，需要人工验证
log:
	@test -f "$(LOG)" || { echo "还没有日志：App 没跑过。先 make install"; exit 1; }
	tail -f "$(LOG)"

# 截图是代码渲染的（Diagnostics.swift），改完 UI 必须重跑并肉眼比对新旧图
shot: build
	@mkdir -p docs/images
	@printf '%s\n' "$(CURDIR)/docs/images" > /tmp/mibuds_snapshot.request
	@open -n "$(APP)" || true
	@sleep 4
	@ls -l docs/images/*.png

# 换新机型时先跑这个：看 SDP 里到底有哪些服务、哪条通道能开
sdp: build
	@rm -f /tmp/mibuds_sdp.txt
	@touch /tmp/mibuds_sdp.request
	@open -n "$(APP)" || true
	@sleep 10
	@cat /tmp/mibuds_sdp.txt 2>/dev/null || echo "还没输出，等几秒再看，或 make log"

probe: build
	@test -n "$(MAC)" || { echo "用法: make probe MAC=48-73-cb-29-14-e4 CH=21,24 SEC=5 MODE=send"; exit 1; }
	@rm -f /tmp/mibuds_probe.txt
	@printf '%s %s %s %s\n' "$(MAC)" "$(CH)" "$(SEC)" "$(MODE)" > /tmp/mibuds_probe.request
	@open -n "$(APP)" || true
	@sleep 14
	@cat /tmp/mibuds_probe.txt 2>/dev/null || echo "还没输出，等几秒再看，或 make log"

doctor:
	@echo "swiftc    : $$(swiftc --version 2>/dev/null | head -1 || echo '缺失 → xcode-select --install')"
	@echo "macOS     : $$(sw_vers -productVersion)"
	@echo "签名证书  : $(shell security find-identity -p codesigning 2>/dev/null | grep -c '$(SIGN_ID)') 个（0 = ad-hoc 签名，每次启动都会问蓝牙权限）"
	@echo "已安装    : $$(test -d /Applications/MiBuds.app && echo 是 || echo 否)"
	@echo "日志      : $(LOG)"
	@echo "构建产物  : $$(test -d $(APP) && echo 有 || echo 无)"

clean:
	rm -rf build
	@echo "已清理 build/"
