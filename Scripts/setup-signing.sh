#!/bin/sh
set -eu
umask 077

signing_name="ImageArchiveReducer Local Development"
signing_keychain="$(security default-keychain -d user | sed 's/^[[:space:]]*"//; s/"[[:space:]]*$//')"

find_identity() {
    security find-identity -v -p codesigning "$signing_keychain" |
        awk -v name="$signing_name" 'index($0, "\"" name "\"") { print $2 }'
}

if [ -n "$(find_identity)" ]; then
    echo "署名証明書は設定済みです: $signing_name"
    exit 0
fi

# 既存の証明書を再発行するとアクセス許可を引き継げないため、上書きしない。
if security find-certificate -c "$signing_name" "$signing_keychain" >/dev/null 2>&1; then
    echo "既存の署名証明書が利用できません。キーチェーンのロック・証明書の信頼設定・秘密鍵を確認してください。" >&2
    exit 1
fi

setup_dir="$(mktemp -d)"
trap 'rm -rf "$setup_dir"' EXIT
trap 'exit 1' HUP INT TERM

cat > "$setup_dir/openssl.cnf" <<'CONFIG'
[req]
prompt = no
distinguished_name = subject
x509_extensions = codesign
[subject]
CN = ImageArchiveReducer Local Development
O = Local Development
[codesign]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
CONFIG

openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
    -config "$setup_dir/openssl.cnf" \
    -keyout "$setup_dir/private-key.pem" -out "$setup_dir/certificate.pem" 2>"$setup_dir/openssl.log" || {
        cat "$setup_dir/openssl.log" >&2
        exit 1
    }

# 一時的なPKCS#12のパスワードは環境変数で渡し、ファイルやログに残さない。
IMAGE_ARCHIVE_REDUCER_P12_PASSWORD="$(openssl rand -hex 32)"
export IMAGE_ARCHIVE_REDUCER_P12_PASSWORD
openssl pkcs12 -export -name "$signing_name" \
    -inkey "$setup_dir/private-key.pem" -in "$setup_dir/certificate.pem" \
    -out "$setup_dir/identity.p12" -passout env:IMAGE_ARCHIVE_REDUCER_P12_PASSWORD \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1

# 秘密鍵を使うアプリはcodesignに限定し、証明書はユーザーのコード署名用途だけ信頼する。
security import "$setup_dir/identity.p12" -k "$signing_keychain" \
    -P "$IMAGE_ARCHIVE_REDUCER_P12_PASSWORD" -T /usr/bin/codesign
unset IMAGE_ARCHIVE_REDUCER_P12_PASSWORD
security add-trusted-cert -r trustRoot -p codeSign \
    -k "$signing_keychain" "$setup_dir/certificate.pem"

if [ -z "$(find_identity)" ]; then
    echo "署名証明書を利用できません。キーチェーンの設定を確認してください。" >&2
    exit 1
fi
echo "署名証明書を設定しました: $signing_name"
