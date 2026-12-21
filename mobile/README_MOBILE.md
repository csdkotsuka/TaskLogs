# TaskLogs スマホアプリ版（PWA / iOS・Android 両対応）

App Store 審査や Xcode ビルド不要で、iPhone・Android のホーム画面に追加して本物のアプリのように使える **PWA（Progressive Web App）** です。
既存の [Code.gs](../Code.gs)（Googleスプレッドシート側）をそのまま使えます。

## 1. GitHub Pages で公開する（最初の1回だけ）

1. GitHub のリポジトリ **`https://github.com/csdkotsuka/TaskLogs`** を開きます。
2. **Settings** → 左メニューの **Pages** を開きます。
3. **Build and deployment** の **Source** で **`Deploy from a branch`** を選びます。
4. Branch を **`main`**、フォルダを **`/docs`** に選択して **Save** をクリックします。
5. 1〜2分待つと、以下のURLでスマホアプリが公開されます：
   - **`https://csdkotsuka.github.io/TaskLogs/`**

## 2. スマホのホーム画面に追加する

### iPhone（Safari）
1. Safari で `https://csdkotsuka.github.io/TaskLogs/` を開きます。
2. 下部の **共有ボタン（□に↑）** → **「ホーム画面に追加」** → **「追加」** をタップします。
3. ホーム画面の **TaskLogs** アイコンからフルスクリーン起動できます。

### Android（Chrome）
1. Chrome で `https://csdkotsuka.github.io/TaskLogs/` を開きます。
2. 右上の **︙（メニュー）** → **「アプリをインストール」**（または「ホーム画面に追加」）をタップします。

## 3. 初期設定（スマホアプリ内）

1. 下部タブの **「設定」** を開きます。
2. **GAS WebアプリURL**（末尾 `/exec`）、**担当者名**、**タスク区分一覧** を入力し **「設定を保存」** をタップします。
3. **「接続テスト」** ボタンで通信を確認できます。

## 主な特徴
- **大きく目立つカラフルなボタン**：片手で押しやすい2列グリッド。計測中はエメラルドグリーン＋太枠で強調。
- **アプリを閉じても計測継続**：開始時刻のタイムスタンプを保持するため、画面ロックや別アプリ切り替え後も正確に経過時間を計算します。
- **オフライン対応**：Service Worker によりオフラインでも起動でき、計測データは端末内の未送信キューに保持してオンライン復帰時・タップ時にまとめて再送します。
- **CORS対応済み**：ブラウザから GAS Web アプリへ送信できるよう `text/plain` 形式で JSON を送信するため、既存の `Code.gs` を無改造で利用できます。
- **CSV書き出し**：下部タブ「履歴」から Excel 対応（UTF-8 BOM）の CSV をダウンロードできます。
