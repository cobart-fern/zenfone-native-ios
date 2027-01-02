# Zenfone Native（iPadネイティブ受信アプリ）

Zenfone 10 の仮想ディスプレイ映像を、AP直結Wi-Fi経由で iPad（第9世代想定）へ
UDP + H.264 で送る既存構成の、Safari/WebRTC を外した低遅延検証用ネイティブクライアント。
Mac なしで GitHub Actions により未署名 IPA を作り、SideStore / AltStore で導入する想定。

## 構成

- ソース単一化: `ZenfoneNative.swiftpm/Sources/ZenfoneNative/` が唯一のソース。
  Swift Playgrounds（.swiftpm）と XcodeGen（`project.yml`）の両方がここを参照する。
- `Protocol.swift` — ワイヤプロトコル（UDP 8767、32バイトヘッダ、ビッグエンディアン）
- `UDPClient.swift` — BSDソケット1本で送受信（受信専用スレッド）
- `FrameReassembler.swift` — frameId単位の再構成・順序保証。UDP順序入れ替わり対策に
  完成フレームを最大25ms保持して古い未完成フレームの完成を待ち、猶予切れで初めて
  欠落宣言（デコーダをキーフレーム待ちにしてから後続を渡す）
- `H264Decoder.swift` — Annex-B解析 → SPS/PPSから `CMVideoFormatDescription` →
  `VTDecompressionSession`（同期デコード、再順序なし、NV12出力、デコード時間計測）
- `MetalVideoView.swift` — `CVMetalTextureCache` でNV12をMetal描画（アスペクトフィット）
- `TouchCaptureView.swift` — タッチ / マウス（hover含む）を正規化座標で TOUCH 送信
- `SessionController.swift` — HELLO/WELCOME、PINGでRTT計測、STATS 2秒間隔送信、
  キーフレーム要求（接続時・欠落検知時・1秒無映像時）
- `ContentView.swift` — 接続パネル + 統計オーバーレイ（受信fps / kbps / RTT /
  デコードms / 破棄数・破棄率・内訳 / タッチ送信状態 / 全画面・ウィンドウ判定）。
  システムジェスチャ遅延（全辺）・ホームインジケータ自動非表示、接続後は
  パネル自動で畳む、統計はタッチを奪わない

## プロトコル要約

- UDPポート 8767、ヘッダ32バイト、payload最大1200バイト、すべてビッグエンディアン
- type: 1 HELLO（`code=123456`）/ 2 WELCOME（`w=1600;h=1200;fps=60`）/
  3 VIDEO（Annex-B H.264断片）/ 4 PING / 5 PONG / 6 TOUCH（28バイト）/
  7 KEYFRAME_REQ / 8 STATS / 9 BYE
- flags bit0 = キーフレーム。詳細は `Protocol.swift` のコメント参照。

## 導入手順（GitHub Actions → SideStore / AltStore）

1. このリポジトリ（`zenfone-ipad-desktop`）を GitHub に push する。
   ワークフローは `.github/workflows/build-ios-native.yml`。
2. GitHub の Actions タブで「Build iOS Native (unsigned IPA)」を実行する
   （`ios-native/**` への push でも自動実行される）。
3. 完了した実行の Artifacts から `ZenfoneNative-unsigned-ipa` をダウンロードし、
   中の `ZenfoneNative-unsigned.ipa` を取り出す。
4. iPad の SideStore（または AltStore）でその IPA をインストールする。
   - 無料Apple ID署名のため**有効期限は7日**。期限が切れたら SideStore で
     Refresh（再署名）するか、IPAを入れ直す。SideStore は同一Wi-Fi上の
     AltServer 不要で再署名できる構成にしておくと楽。
   - 無料アカウントでは同時にインストールできるサイドロードアプリ数にも上限がある。

## 代替: Swift Playgrounds

1. `ZenfoneNative.swiftpm` フォルダを iPad の「ファイル」等へコピーする
   （AirDrop / iCloud Drive など）。
2. Swift Playgrounds で開いて実行する。ソースは上記と同一なので挙動は同じ。
   - ローカルネットワーク権限の説明文は `Package.swift` の
     `capabilities: [.localNetwork(...)]` で宣言している。

## 接続手順

1. Zenfone 側アプリで送信を開始し、表示される6桁コードを確認する。
   iPad を Zenfone のAP（テザリング）に接続する。
2. 本アプリを開き（横向き固定）、6桁コードを入力して「接続」。
   - Zenfone IP欄は空欄でよい（ブロードキャストHELLOで自動検出する）。
     検出できない場合は Zenfone のAP側IP（例 `192.168.43.1`）を手入力する。
   - 初回は iOS の「ローカルネットワーク」許可ダイアログが出るので許可する。
     拒否した場合は 設定 → プライバシーとセキュリティ → ローカルネットワーク
     で本アプリをONにする。
3. 映像が全画面表示され、右上に統計が出る。タッチ・マウス（hover含む）は
   映像矩形で正規化して Zenfone へ送られる。接続すると接続パネルは自動で畳まれる。
4. 「パネルを隠す」で接続パネルを消せる。「キーフレーム要求」は手動再同期用。

## ウィンドウ移動の検証（全画面が必須）

分割表示・Slide Over・Stage Manager・Swift Playgrounds のウィンドウ表示では、
上端ドラッグは iPadOS のウィンドウ操作として奪われ、アプリにタッチが届かない。
これはアプリ内 API では上書きできない（IPA版でも同じ。`UIRequiresFullScreen` は
分割表示への参加を防ぐが、Playgrounds 実行時のウィンドウは防げない）。
検証時はウィンドウを最大化（全画面）するか、設定→ホーム画面とDock→
マルチタスクで Stage Manager を切ること。アプリはウィンドウ表示を検出して
画面下部に警告を出し、統計の「表示」行にも出す。
画面端スワイプは全辺とも遅延設定済み（1回目はアプリに届き、2回目で
システム動作）。タッチが届いているかは画面上の円マーカー（cancel時は赤）と
統計の「直近タッチ / タッチ d/m/u / タッチcancel」で確認できる。
cancel が増える場合は iPadOS にタッチを奪われている。

## 遅延比較の測り方（Safari/WebRTC版との比較）

同じ Zenfone・同じAP・同じ解像度/fpsで、表示経路だけを替えて比べる。

1. **RTT**: 統計オーバーレイの RTT ms（PING/PONG、1秒間隔）を見る。
   これはネットワーク往復のみで、映像遅延そのものではないが下限の目安になる。
2. **デコード時間**: デコード ms（`VTDecompressionSessionDecodeFrame` の実測）。
   WebRTC版ではこの内訳が見えないので、ネイティブ側の優位の切り分けに使う。
3. **体感遅延（本命）**: Zenfone 側でミリ秒表示のタイマー画面を映し、
   iPad画面と Zenfone画面（またはZenfoneに接続した表示）を同一フレームに
   入れて別カメラで撮影し、表示値の差を読む。240fpsスローモーション撮影だと
   約4ms刻みで読める。タッチ遅延は「iPadをタップ→画面が反応するまで」を
   スローモーションで数える。
4. **安定性**: 受信fps / kbps / 破棄フレーム数の増え方を1分間観察する。
   破棄が増え続ける場合はWi-Fi品質か送信側の断片化・ビットレートを疑う。
5. 比較時は両経路とも同じ条件（距離・チャンネル・解像度・fps・ビットレート）で
   測り、数回測って中央値を取る。

## 未検証範囲

- この開発環境は Linux のため iOS ビルド・実機動作は未検証。
  GitHub Actions（macosランナー）での初回ビルドでコンパイル確認すること。
- ブロードキャストHELLOの到達性はAP実装依存。届かない場合はIP手入力で回避できる。
- 色変換は画素バッファの YCbCr マトリクス添付（BT.601/709）で切り替え、
  無ければ BT.709・リミテッドレンジ前提。送信側エンコーダ設定と合わない場合は
  色がわずかにずれる可能性がある。
