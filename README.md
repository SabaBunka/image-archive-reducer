# 画像アーカイブ容量削減

## 解説と使い方

画像アーカイブの容量削減用macOSアプリのひな形です。現在は案内画面のみを表示し、画像やアーカイブの読み取り・変換・削除は行いません。

`フォルダ名検索`と同様に、単一の`source.swift`、ビルド・署名スクリプト、VS Codeのデバッグ設定で構成しています。詳細は`仕様書.md`を参照してください。

## ビルド方法

Apple SiliconのMacとXcode Command Line Toolsが必要です（macOS 13以降向け）。リポジトリ直下で実行します。

初回のみ、専用の署名証明書を設定します。

```sh
./Scripts/setup-signing.sh
```

配布用ビルドは次のコマンドで作成します。

```sh
./Scripts/build-app.sh
```

プロジェクト直下に`画像アーカイブ容量削減.app`が生成されます。開発用ビルドは`./Scripts/build-app.sh debug`です。

VS CodeではSwift拡張（`swiftlang.swift-vscode`）を導入し、このフォルダを開いてF5でデバッグ用ビルド・起動できます。
