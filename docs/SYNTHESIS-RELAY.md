# 返信文 → VM irodori合成 → iPhone再生 の受け渡し設計

Date: 2026-12-19。根拠は公式SDKスナップショット
`muse-gadget-sdk/linux/` の README / AGENTS.md / `muse_api.py` /
`commands.py` / `link_client.py` / `muse_turn.py` のテキスト閲覧のみ
（外部コードは実行していない）。既存検証値（`ARCHITECTURE.md`）:
常駐irodori-cpu serve で約5.8秒の音声を2.2–2.5秒で合成、MP3 92,544バイト
（48kHz mono）、ラッパー初回（モデルロード込み）4.6秒。採用声は
seed 77 / speed 0.9 / `~/workspace/irodori/adopted.voice.gguf`。

## 結論（推奨経路）

**公開トンネルは開けない。** 音声は、iPhoneアプリが既に持つ
認証付きガジェットセッション（Noise暗号化、デバイストークン認証）の
中で完結させる:

1. アプリがターンごとに `turn_id`（UUID）を発行し、専用サイドチャットへ
   `[irodori-turn:<uuid>]` マーカー付きで `send_chat` / `send_voice` する。
   送信前に `/chat/subscribe` を開き、返信文は通常どおり表示する。
2. VM側のClaudeエージェントが返信の「読み上げ文」（表示文とは別に
   簡潔化したもの、目安300字・上限1,500字）を
   `vm/irodori_voice_server.py --text-file <file> --turn-id <uuid>` で合成し、
   `~/workspace/irodori-iphone/outbox/` にMP3パート＋manifestを書く。
   manifestを最後に書く（コミットポイント）ので、途中状態は見えない。
3. アプリは決定論的パス `outbox/<sha256(turn_id)[:32]>.json` を
   `GET /fs/raw/<path>` でポーリングし、manifest検証（パス・SHA-256・
   サイズ・期限）後にMP3パートをRange取得して順次再生する。

理由: 新しい公開面・新しい秘密・新しい常駐プロセスがゼロ。
認証はペアリング済みデバイストークン＋Noiseセッションそのもの。
アプリは自分で計算できるパス以外を一切fetchしないので、
manifestを書ける側がアプリを任意ファイル取得へ誘導できない。

Phase 2（任意）: アプリが `voice.ready` コマンドを登録し、エージェントが
合成完了時に小さなinvoke（turn_idのみ）で知らせる。ポーリング遅延
（平均0.25–0.5秒）が消える。invokeを取りこぼしてもポーリングが
フォールバックになるので、必須経路にはしない。

## SDKから確認できた制約（設計の前提）

- デバイスコマンドは **VM→デバイス向き**（`link.invoke` / `link.result`）。
  アプリからVMの合成を直接呼ぶAPIは無い。`commands.py` のドロップイン
  コマンドも「Museがデバイス上で実行するもの」で、逆向きではない。
- コントロールメッセージ上限256KiB、コマンド出力は各ストリーム96KiBで
  切断、同時invoke最大4、コマンドtimeoutは既定30秒・最大600秒
  （`link_client.py`, `executor.py`, `commands.py`）。
- `LinkSession.request()` で `GET /chat/history`、`GET /fs/raw/<path>`
  （Range対応、206 or 200）、`POST /fs/upload`（multipart、全体書き込み）が
  使える。ただしREADMEは「これらのデバイストークン操作を有効化した
  サーバーでは」と条件付き。バッファ済み応答は1MiB上限なので
  Rangeは256KiB程度に刻む。ファイルパスはサーバーのファイルルート
  相対で、ルートがVM上のどこかは未記載（要プローブ、下記）。
  `POST /fs/read` / `/fs/write` はオーナー専用でデバイスは403。
- 返信イベント（`muse_turn.py` の `Reply`）はテキストのみ。
  添付バイナリをガジェットへ渡すフィールドは文書化されていない。
- `stream_tts(message_id)` は組み込みTTSのMP3を返すが、irodoriの声では
  なく、voiceモダリティの返信が前提。フォールバック候補止まり。
- デバイストークンは3時間ごとにローテーション（`service.py`）。
  Swift移植側でこの作法（ジャーナル、単回リフレッシュ）を守る必要がある
  が、それはペアリング担当の範囲。
- `device.guide`（最大4,096バイト）で、デバイスの使い方をエージェントへ
  宣言できる。合成手順の指示はここに置くのが正規の置き場所。

## 候補比較

| 経路 | 認証 | 方向/上限 | 遅延 | 確実性 | 判定 |
|---|---|---|---|---|---|
| A. エージェント合成＋outbox＋`/fs/raw`取得 | デバイストークン＋Noise | pull、Rangeで1MiB超も可 | 合成2.2–2.5s＋ポーリング平均0.25–0.5s | エージェントが手順を守るかに依存 | **推奨** |
| B. `voice.play` invokeでMP3をpush | 同上 | VM→アプリ、params上限はサーバー側未文書化（クライアント受信4MiB、コントロール256KiBが目安）。92.5KB→base64約123KBは短文なら収まるが長文は分割invoke必須 | ポーリング無し | アプリのバックグラウンド受信、オフライン時のinvoke挙動が未検証。再生完了までエージェントのターンが拘束されうる | 音声本体は却下。`voice.ready`通知のみPhase 2 |
| C. `/fs/upload` inbox＋VM常駐watcher合成 | デバイストークン＋HMAC署名（`relay.py`実装済み） | pull/poll | ポーリング間隔依存 | エージェントの気まぐれは消えるが、VMで常駐プロセスが生き続けるか（サスペンド/再起動）が未検証。新規常駐は攻撃面も増える | Phase 2候補。常駐可否の検証後 |
| D. VM上にLinux SDKガジェット常駐、`voice.synthesize`登録 | 別ペアリング＋SDKトークン | 結果はエージェントへ返るだけ（96KiB切断）でアプリへは別途配送が必要 | — | エージェントは既にVM上で直接合成できる。追加ペアリングと `system.run` 級の権限面だけ増える | 却下 |
| E. チャット添付（音声添付/sandboxリンク）をsubscribeで受ける | セッション内 | `Reply`はテキストのみ、添付フィールド未文書化 | — | リンク文字列が返信文に載る形ならAの変形に過ぎない | 依存しない |
| F. 組み込み `stream_tts` | セッション内 | MP3ストリーム、上限8MiB | 低い | 確実だが採用声ではない | フォールバックのみ |
| G. 公開トンネル＋Bearer/HMACでラッパー直結 | 自前トークン | 直接 | 最低 | 公開面・トークン漏洩・総当たり/DoSを自前で守る必要 | **却下（開けない）** |
| H. Tailscale等のプライベートoverlay | overlay認証 | 直接 | 低い | iOS NetworkExtensionのentitlement、VM参加による露出変化が未検証 | 将来候補、今は不要 |

## 推奨経路の詳細

### ターンの流れ

```
iPhone app                                   Muse VM
  turn_id = UUID()
  subscribe_chat(session_id=専用サイドチャット)
  send_voice/send_chat("[irodori-turn:<uuid>] ...")
        ───────────────────────────────────▶  エージェントが返信を構成
  返信文を表示（delta）                          読み上げ文を /tmp に書き
  manifestをポーリング開始（500ms→2s backoff）   irodori_voice_server.py
        ◀─── GET /fs/raw/.../outbox/<key>.json   --text-file ... --turn-id <uuid>
  manifest検証 → MP3パートをRange取得            outbox/<key>.part0.mp3 ...
  SHA-256検証 → 順次再生（次パート先読み）        outbox/<key>.json（最後）
```

- 専用サイドチャットを使う理由: マーカーや合成指示がメインチャットを
  汚さない、`owns_chat` として返信の帰属判定が確実になる。
- `turn_id` をアプリ発行にする理由: エージェントは最終返信の
  `message_id` を送信前に知らないため、message_idキーでは
  「返信より先に音声を用意する」ができない。turn_idなら両者が
  最初から同じキーを計算できる。
- 読み上げ文は表示文と分ける。長い返信を全文読むと合成時間も再生時間も
  膨らむ（5.8秒音声で合成2.2–2.5秒。500字級のスケーリングは未検証）。
  目安300字、上限1,500字、500字ごとに文境界で分割合成しパート再生。
  manifestに `spoken_text` を入れるので字幕表示と照合ができる。

### device.guide に載せる指示（案、4,096バイト以内）

> このデバイスからのメッセージには `[irodori-turn:<uuid>]` が付く。
> 返信する前に、読み上げ用の簡潔な日本語文（目安300字以内、記号・URL・
> コードは読まない）をUTF-8ファイルに書き、次を実行してから返信すること:
> `python3 ~/workspace/irodori-iphone/vm/irodori_voice_server.py --text-file <file> --turn-id <uuid>`
> 実行が失敗したら、その旨を返信文に含める。マーカー自体は返信に含めない。

エージェントが毎回守るかは未検証（下記プローブ2）。守れなかった場合の
フォールバックが必須になる理由がこれ。

### アプリ側ポーリング仕様（ios-app担当への契約）

- パス: `<OUTBOX_PREFIX>/outbox/<sha256(turn_id)[:32]>.json`。
  `OUTBOX_PREFIX`（ファイルルート相対でworkspaceがどう見えるか）は
  プローブ1で確定するまで定数として分離する。
- 間隔: 送信直後から500ms、10回失敗で1s、以降2s。締切は返信完了後60秒
  （送信から最大120秒）。404は「未生成」として扱う想定だが、
  エラー表現はプローブで確認する。
- manifest検証は `vm/relay.py` の `validate_manifest` と同一規則を
  Swiftへ移植: version、turn_id一致、seed=77/speed=0.9、期限内、
  パートパスが自分の計算値と完全一致、サイズ上限（パート1MiB・合計8MiB）。
- MP3取得は `Range: bytes=<start>-<start+262143>`。206でなく200で
  全体が返る場合も受け入れる。取得後にSHA-256とサイズを検証してから再生。
- フォールバック梯子: ①締切超過→同じturn_idで合成リクエストを1回だけ
  追送（エージェント再試行）→②それでも無ければ端末内
  AVSpeechSynthesizer（ja-JP）で読み上げ文相当を表示文から読む、
  または無音でテキストのみ。組み込み `stream_tts` はvoiceモダリティ
  前提のため、textモダリティ運用では使えない点に注意。

### VM側の実装（今回実施）

- `vm/relay.py`: 決定論的パス、文分割、manifest生成/検証、outbox原子書き
  （パート→manifest順、0600）、期限・容量prune（24時間/200MB）、
  HMAC署名リクエスト検証（時刻窓±120秒、nonceリプレイ防止、上限付き
  キャッシュ）、ワンタイムトークン（将来用）。秘密は引数で受け取るのみで
  ファイル保存しない。
- `vm/irodori_voice_server.py` 硬化:
  - サーブには `IRODORI_VOICE_TOKEN`（32字以上、環境変数のみ）が必須。
    未設定なら起動拒否（従来の「トークン無し＝全許可」を廃止）。
  - 非ループバックbindはトークンがあっても拒否（平文HTTPにBearerを
    載せない）。公開トンネル前提の経路をコードからも消した。
  - `/health` も認証必須。エラー応答は汎用化（パスや上流本文を漏らさない）。
  - 合成キュー上限4（超過は429）、本文・テキスト検証、`X-Audio-Sha256` 付与。
  - `--text-file`＋`--turn-id` でoutboxコミットまで一括実行。
    ワンショットCLI（`--text`のみ）は従来どおり。
- `vm/test_relay.py`: 上記13テスト。irodori実合成は呼ばず、
  認証・署名・リプレイ・manifest改竄・outbox・prune・HTTP認証を検証。
  実行結果: 13 tests OK（2026-12-19）。

トークンの渡し方: サーバーを常駐させるシェルと呼ぶ側で同じ環境変数を
共有する（例: そのセッション内で生成してexport）。ファイルには書かない。
なお推奨経路ではエージェントはCLIワンショットで合成するため、
HTTPサーバー常駐自体が必須ではない。常駐serveの利点はモデルロード
（初回4.6秒→2.2–2.5秒）の回避で、エージェントが都度CLIを叩く場合は
irodori-cpu serve側の常駐が効く。ラッパーHTTPは将来のwatcher（経路C）が
使う想定で認証必須化した。

### セキュリティ整理

- 新規公開面なし。ラッパーはループバック＋必須Bearer、非ループバック拒否。
- 音声取得の認証はデバイストークン＋Noise。URLにワンタイムトークンを
  載せる方式はログ漏洩の元なので使わない（実装は将来用に隔離）。
- アプリは計算可能なパス以外fetchしない＋SHA-256検証。
  outboxに書ける側（エージェント/VM内プロセス）がアプリを
  任意ファイル取得や改竄音声再生へ誘導できない。
- outboxはMP3とmanifestのみ、0600、24時間でprune。
  `spoken_text` は返信文の要約で、チャット自体と同じ機密区分。
- 経路C（inbox）ではHMAC署名必須: チャット内容や他デバイスが
  合成（CPU消費）を勝手にトリガできないようにする。署名鍵は
  アプリKeychainとVM側環境変数に置き、ファイル平文保存しない。
  鍵の初期配布方法は経路C採用時に別途決める（未決）。
- ログにテキスト・トークンを出さない（現行ラッパーはパスと状態のみ）。

## 未検証点とプローブ手順（ペアリング後に実施）

1. **`/fs/raw` の有効性とファイルルート**: ペアリング済みデバイスから
   `GET /fs/raw/<候補パス>` を叩き、既知ファイル（例:
   `vm/prototype-adopted.mp3` をoutboxへ置いたもの）が取れるか、
   パス候補（`workspace/irodori-iphone/outbox/...` /
   `irodori-iphone/outbox/...` / その他）のどれが正か、Rangeの206応答、
   未生成ファイルのエラー表現（404か）、1MiB超の扱いを確認する。
   これが推奨経路の成立条件そのもの。取れなければ経路B/Cの再評価が必要。
2. **device.guide遵守率**: 専用サイドチャットで20ターン回し、
   返信完了時点でmanifestが存在する割合と遅延分布を測る。
   低ければ経路C（watcher）か、返信後の追送リクエスト常態化を検討。
3. **`voice.ready` invoke**: 登録・配送・params上限・アプリ
   バックグラウンド/オフライン時の挙動。Phase 2判断材料。
4. **添付フィールド**: sandboxリンク付き返信の生イベントを採取し、
   `Reply` テキスト以外に何が載るか確認（依存はしないが、あれば
   ポーリング不要化の可能性）。
5. **長文合成スケーリング**: 300字/500字/1,500字（3パート）の
   合成時間とMP3サイズ。読み上げ上限の根拠にする。
6. **VM常駐プロセスの生存**: watcherを置いた場合、VMサスペンド/
   再起動を跨いで生きるか。経路Cの前提。
7. **iOSバックグラウンド**: Noiseセッションとsubscribeが
   バックグラウンドで維持できるか（アプリ担当と共通の未検証点）。
8. **`/fs/upload` の有効性と上限**: 経路C採用時のみ。multipart形式と
   サイズ上限、書き込み先ルートの確認。

## 担当境界

- 本設計の成果物: `docs/SYNTHESIS-RELAY.md`、`vm/relay.py`、
  `vm/test_relay.py`、`vm/irodori_voice_server.py`（硬化＋outbox CLI）。
- ios-app担当へ渡す契約: turn_id発行とマーカー、ポーリング仕様、
  manifest検証規則（`relay.py` が正）、フォールバック梯子、
  `OUTBOX_PREFIX` 定数の分離。
- 未実施: 実合成の再実行（既存検証値を引用）、SDKコードの実行、
  ペアリング、トンネル開設、秘密情報の生成・保存。
