# AltStore導入チェックリスト（Macなし / Windows + 無料Apple ID）

作成: 2026-12-19。前提: Macなし、Windows PC、iPhone 17 Pro Max、
無料Apple ID + AltStore **Classic**、GitHub Actions（macOSランナー）で
未署名IPAをビルド、7日ごとの更新を受け入れる。

> **最初に知っておくこと**
> - 使うのは **AltStore Classic**（AltServer経由で任意のIPAを入れる方式）。
>   AltStore PALは別物で、自分のIPAを自由に入れる用途には使えない。
> - 無料Apple IDの署名は **7日で失効**し、失効するとアプリは開けない。
>   同時に有効化できるサイドロードアプリは **最大3つ**（AltStore自身も1枠使う）。
>   App IDは7日間で最大10個まで。
> - 現在のアプリは骨組み（UI＋録音＋再生）で、Museとのペアリング／通信は
>   未実装（`MuseGadgetClient`はスタブ）。この手順で「入れて開ける」ところまで
>   確認でき、ペアリングは実装後の手順として末尾に置いてある。
> - Apple IDのパスワード、SDKトークンは **チャットに貼らない**。
>   入力先はAltServer／アプリ／発行ページだけ。

公式情報源（手順の裏付け。画面表記が変わったらこちらを優先）:

- AltStore公式FAQ「How to Install (Windows)」:
  https://github.com/altstoreio/faq/blob/HEAD/altstore-world/how-to-install-altstore-windows.md
  （現行版では iTunes は **Microsoft Store版**、**iCloudは不要**。
  古い解説記事の「Apple公式サイト版iTunes＋iCloud必須」は現行FAQと異なるので従わない）
- AltStore公式サイト（AltServer配布元）: https://altstore.io

---

## 0. 用意するもの

- [ ] Windows PC（Windows 10以降）
- [ ] iPhone 17 Pro Max と、データ通信できるUSB-Cケーブル
- [ ] 無料Apple ID（普段のものでよい。有料Developer Programは不要）
- [ ] GitHubアカウント（なければ本人が作成。無料でよい）
- [ ] 自宅Wi-Fi（Windows PCとiPhoneが同じネットワークに入れること）

## 1. GitHubリポジトリ作成とpush

- [ ] GitHubで **Private** リポジトリを新規作成する（例: `irodori-voice-ios`）。
      README等の自動生成はオフでよい。
      - Private推奨の理由: コードを公開しないため。ただしPrivateでは
        ActionsのmacOSランナーは無料枠を消費する（publicは無料）。
        ビルドは必要なときだけ手動実行すれば枠はほぼ問題にならない。
        使用量は GitHub → Settings → Billing で確認できる。
- [ ] pushするファイルは次の範囲だけにする:
  - `.github/workflows/ios-unsigned.yml`（リポジトリ直下。**これが実際に動く**）
  - `ios-app/project.yml`、`ios-app/Info.plist`、`ios-app/.gitignore`
  - `ios-app/Sources/*.swift`、`ios-app/README.md`
  - `ios-app/.github/workflows/ios-unsigned.yml`（同一内容の控え。あっても害はない）
  - 任意: `docs/` の文書
- [ ] **pushしないもの**: `muse-gadget-sdk/`（別リポジトリの複製）、
      `vm/` の音声ファイル、トークン・パスワード類、生成された
      `IrodoriVoice.xcodeproj/` や `*.ipa`（`.gitignore`済み）。
- [ ] push方法はどちらでもよい:
  - Git for Windowsを使う場合（リポジトリ直下 = `irodori-iphone/` として）:
    ```
    git init
    git add .github ios-app docs
    git commit -m "IrodoriVoice unsigned IPA build"
    git branch -M main
    git remote add origin https://github.com/<ユーザー名>/<リポジトリ名>.git
    git push -u origin main
    ```
  - Web画面の「Upload files」で上げる場合: `.github` フォルダが
    アップロード対象から漏れやすい。上げたあとリポジトリ直下に
    `.github/workflows/ios-unsigned.yml` が見えるか必ず確認する。
    見えなければActionsは動かない。

## 2. Actions実行とIPA取得

- [ ] GitHubのリポジトリ → **Actions** タブ →
      「iOS unsigned IPA (AltStore route)」→ **Run workflow**（branch: main）。
      （`ios-app/` 配下を変更してpushしたときも自動で走る）
- [ ] 実行が緑（成功）になるまで待つ。初回はXcodeGen導入分だけ少し長い。
- [ ] 失敗したら、失敗したステップのログを開いて末尾のエラー行を控える。
      よくある原因: `project.yml` の配置違い（手順1のファイル範囲を確認）、
      Swiftのコンパイルエラー（ソース側の問題。ログをそのまま共有すれば直せる）。
- [ ] 成功した実行ページ下部の **Artifacts** から
      `IrodoriVoice-unsigned-ipa` をダウンロードする（zipで届く）。
- [ ] zipを展開し、`IrodoriVoice-unsigned.ipa` があることを確認する。
      同梱の `.sha256` は任意で照合用。IPAは未署名なので、この時点では
      iPhoneに直接入れても開けない（署名はAltStoreが行う）。

## 3. WindowsにAltServer導入

公式FAQの現行手順どおり:

- [ ] **Microsoft Store** から最新版 **iTunes** をインストールする。
      iCloudは現行FAQでは不要（入れなくてよい）。
- [ ] https://altstore.io から **AltServer for Windows** をダウンロードする
      （配布元は公式サイトのみ。検索広告や野良サイトのものは使わない）。
- [ ] `AltInstaller.zip` を展開し、`Setup.exe` を実行してインストールする。
- [ ] Windowsの検索で「AltServer」と入力し、**管理者として実行**する。
      ファイアウォールの確認が出たら **プライベートネットワーク** への
      アクセスを許可する。タスクバー右下（通知領域）にAltServerの
      アイコンが出れば起動している。

## 4. AltStoreをiPhoneへ導入

- [ ] iPhoneのロックを解除した状態でUSBケーブル接続し、
      「このコンピュータを信頼しますか？」が出たら **信頼** をタップする。
- [ ] WindowsでiTunesを開き、自分のApple IDでサインインする。
- [ ] iTunesでiPhoneを選択し、**「Wi-Fi経由でこのiPhoneと同期」**
      （Wi-Fi sync）を有効にする。← 後の無線更新に必要。
- [ ] タスクバーのAltServerアイコン → **Install AltStore** → 自分のiPhoneを選ぶ。
- [ ] Apple IDのメールアドレスとパスワードを入力する。
      公式FAQによれば、認証情報はAppleにのみ送信される。
      2要素認証の確認が来たらiPhone側で承認する。
- [ ] 「AltStoreがインストールされました」という通知を待つ。
      ホーム画面に出てこない場合はiPhoneを再起動する（公式FAQ記載）。

## 5. 証明書の信頼とDeveloper Mode有効化

AltStoreを開く前に、iPhone側で2つ設定する（順序は公式FAQどおり）:

- [ ] **証明書を信頼**: 設定 → 一般 → VPNとデバイス管理
      （iOSのバージョンで表記が少し違うことがある。「一般」の下の方にある）
      → 自分のApple IDのプロファイル → **信頼** → もう一度 **信頼**。
- [ ] **Developer Mode有効化**: 設定 → プライバシーとセキュリティ →
      **デベロッパモード** をオン → 再起動を求められたら再起動 →
      再起動後の確認ダイアログで有効化を確定し、パスコードを入力する。
      - 「デベロッパモード」の項目自体が見当たらない場合は、先に手順4の
        AltStore導入を済ませてからもう一度この画面を見る。
- [ ] ホーム画面からAltStoreを開き、Apple IDでサインインを求められたら
      同じApple IDでサインインする。

## 6. アプリ（IPA）導入

- [ ] IPAをiPhoneで選べる場所に置く。方法はどれでもよい:
  - Windowsのブラウザで iCloud Drive（icloud.com）に
    `IrodoriVoice-unsigned.ipa` をアップロードし、iPhoneの「ファイル」
    アプリでダウンロードする。
  - 自分宛てにメール添付し、iPhoneで添付ファイルを「ファイル」に保存する。
- [ ] AltStoreを開く → **My Apps** タブ → 左上の **＋** → 保存したIPAを選ぶ。
- [ ] このとき **AltServerがWindowsで起動していて、iPhoneとPCが
      同じWi-Fiにいる**（またはUSB接続中）ことを確認する。
      署名とインストールはAltServer経由で行われる。
- [ ] インストール完了後、ホーム画面の **IrodoriVoice** を開く。
      アバター画面と「押して話す」ボタンが出れば導入成功。
      （マイク許可を求められたら許可する。現段階では録音までで、
      Museへの送信は未実装のためエラー表示になるのが正常）
- [ ] 有効枠の確認: AltStore＋IrodoriVoiceで2枠使用中。残り1枠。
      他のサイドロードアプリを入れるときは枠に注意する。

## 7. 7日更新（失効させない運用）

- [ ] 仕組み: AltStoreは期限が近づくとバックグラウンドで自動更新を
      **試みる**。ただし条件が揃わないと更新されない:
  - Windows PCの電源が入っていて、AltServerが起動している
  - iPhoneとPCが **同じWi-Fi** にいる（またはUSB接続中）
  - iTunesのWi-Fi syncが有効（手順4で設定済み）
- [ ] 自動更新を当てにしきらず、**週1回**は自分で確認する:
      AltStore → My Apps で残り日数を見て、少なければ **Refresh All** を押す。
      PCの前で、同じWi-Fiにいる状態で押すのが確実。
- [ ] 出張などで1週間以上PCに触れないと失効し、アプリもAltStoreも
      開けなくなる。その場合は帰宅後に手順4（AltServerからInstall AltStore）
      からやり直す。アプリのデータ自体は消えないが、再導入の手間がかかる。
- [ ] AltServerをWindows起動時に自動起動するよう設定しておくと、
      自動更新の成功率が上がる。
- [ ] 新しいビルドを入れるときは、手順2で新しいIPAを取り、手順6で
      上書き導入する。Bundle ID（`com.irodorivoice.app`）は変えないこと。
      変えると別アプリ扱いになり、App ID枠を余分に消費する。

## 8. SDKトークン発行（ペアリング実装後）

※ 現段階のアプリはペアリング未実装なので、ここから先は実装が入ってから。

- [ ] ブラウザで https://gadgets.muse.ai/settings/sdk-tokens を開き、
      SDKトークンを発行する。
- [ ] トークンは秘密情報。**チャット・GitHub・メモアプリに貼らない**。
      入力先はアプリのペアリング画面だけ。漏れたら同ページで失効させる。

## 9. ペアリング（ペアリング実装後）

- [ ] 同じiPhone同士ではBluetoothペアリングできないため、初回ペアリングは
      別の端末（Xiaomi 14T）のMuseアプリを使う想定:
      Museアプリ → 設定 → Devices → Developer mode →
      **Allow community devices** をオンにする。
- [ ] IrodoriVoice側でペアリング開始＋SDKトークン入力 →
      Xiaomi側のMuseアプリに現れるデバイスを選んで承認する。
- [ ] ペアリング後はiPhone単体で通信する想定（実装仕様は
      `docs/ARCHITECTURE.md` 参照。未確定部分を含む）。

---

## つまずいたときの切り分け

| 症状 | まず確認すること |
|---|---|
| Actionsにワークフローが出ない | リポジトリ直下 `.github/workflows/ios-unsigned.yml` があるか（手順1） |
| Actionsが赤い | 失敗ステップのログ末尾。`project.yml` 配置かSwiftエラーか切り分ける |
| AltServerのメニューにiPhoneが出ない | iPhoneのロック解除・「信頼」・iTunesで認識されているか・ケーブルがデータ通信用か |
| AltStore導入で認証エラー | Apple ID／パスワードの再確認、2要素認証の承認、iTunes側のサインイン状態 |
| AltStoreが開けない（信頼されていない） | 手順5の証明書信頼とDeveloper Modeの両方 |
| IPA導入が進まない | AltServer起動中か、同じWi-Fiか、My Appsの有効枠（3つ）が埋まっていないか |
| 7日過ぎて開けない | 失効。PCと同じWi-FiでAltStoreのRefresh All。AltStore自体も開けなければ手順4から再導入 |
| 自動更新されない | PC電源・AltServer起動・同一Wi-Fi・Wi-Fi syncの4条件（手順7） |

## やらないこと

- 有料Developer Programへの登録（この経路では不要。7日更新が苦痛になったら再検討）
- 企業証明書・共有証明書を使う野良署名サービス（失効と規約違反のリスク）
- トークンやApple IDパスワードをGitHubのSecretsやリポジトリに入れること
  （このワークフローは秘密情報を一切使わない設計）
