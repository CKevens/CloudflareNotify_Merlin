#!/bin/sh
# =============================================================================
# 打包脚本：把 cfnotify/ 源码目录打成 ASUSGO 软件中心可安装的 cfnotify.tar.gz
# 用法：sh build.sh   -> 生成 ./cfnotify.tar.gz（一级目录为 cfnotify）
# =============================================================================
set -e
DIR=$(cd $(dirname $0); pwd)
cd "$DIR"
rm -f cfnotify.tar.gz
# 一级目录名必须等于 module 名，install.sh 依赖 DIR##*/ 推断模块名
tar -czf cfnotify.tar.gz cfnotify
echo "已生成：$DIR/cfnotify.tar.gz"
ls -lh cfnotify.tar.gz
