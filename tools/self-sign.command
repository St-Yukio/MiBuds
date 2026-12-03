#!/bin/zsh
# 在本机生成一张自签名证书，用它重签 MiBuds
#
# 为什么需要这一步：
#   未经签名的 App，macOS 无法记住你授予的蓝牙权限，每次启动都会问一次。
#   用固定证书签名后，权限记录就绑在证书上，只需允许一次。
#
# 用法：双击运行，或 chmod +x 后 ./self-sign.command
# 需要：Xcode 命令行工具（xcode-select --install）
set -e
cd "$(dirname "$0")/.."

NAME="MiBuds Local Signer"

# 优先签已安装的版本，否则签本地构建产物
if [[ -d "/Applications/MiBuds.app" ]]; then
  APP="/Applications/MiBuds.app"
elif [[ -d "build/MiBuds.app" ]]; then
  APP="$(pwd)/build/MiBuds.app"
else
  echo "找不到 MiBuds.app，请先运行 ./build.sh"
  exit 1
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "==> 1/3 生成证书"
cat > "$TMP/c.cnf" <<'CNF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = MiBuds Local Signer
O = Local Development
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP/k.key" -out "$TMP/c.crt" \
  -days 3650 -config "$TMP/c.cnf" >/dev/null 2>&1
openssl rsa -in "$TMP/k.key" -traditional -out "$TMP/k.pem" 2>/dev/null

echo "==> 2/3 导入登录钥匙串"
# 注意：证书与私钥要分开导入，OpenSSL 3 生成的 p12 会被 macOS 拒绝
security import "$TMP/c.crt" -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign >/dev/null
security import "$TMP/k.pem" -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign >/dev/null

echo "==> 3/3 重新签名 $APP"
codesign -s "$NAME" --force "$APP"
codesign -d -r- "$APP" 2>&1 | grep designated || true

echo ""
echo "完成。重新打开 MiBuds.app，点一次「允许」，之后不会再问。"
read -r "?按回车关闭窗口"
