SHELL := /bin/bash

.PHONY: help check build package package-check install probe permaudit release-check

help:
	@printf '%s\n' \
	  'make check         静态检查：版本、七份文档、脚本、打包白名单' \
	  'make build         编译 PadLink.app' \
	  'make package      把 PadLink.app + src + 文档打成一个 zip' \
	  'make package-check 检查最新 zip 是否完整' \
	  'make install       安装到 /Applications 并拉起登录项' \
	  'make probe         查看当前安装版自检' \
	  'make permaudit     查看权限与登录项状态' \
	  'make release-check 编译后做完整检查'

check:
	./scripts/check.sh --fast

build:
	./build.sh

package:
	./package.sh

package-check:
	./scripts/check.sh --package

install:
	./install.sh

probe:
	/Applications/PadLink.app/Contents/MacOS/PadLink --probe

permaudit:
	/Applications/PadLink.app/Contents/MacOS/PadLink --dev --permaudit

release-check:
	./scripts/check.sh --build
