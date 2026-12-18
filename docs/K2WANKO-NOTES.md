# 本家（コキチーズさん @k2wanko）の署名・導入方法 調査メモ

調査日: 2026-12-19
対象投稿: https://x.com/k2wanko/status/2132842390004400186

## 結論

**不明。** 公開情報からは、コキチーズさんが独自iPhoneアプリを
AltStore／無料Apple ID／有料Developer Program／TestFlight の
どれで署名・導入しているかは確認できなかった。
推測で断定しない。確実に知るには本人に聞くしかない。

## 確認できたこと（公開情報）

検索スニペットおよびプロフィールミラーで確認できた範囲:

- 独自のiPhoneアプリであり、Muse Gadget SDKを利用している旨を
  本人が返信で述べている。
  - 根拠: https://www.nitter.cf/k2wanko
    （「独自のiPhoneアプリです / Muse Gadget SDK を利用しています」）
- 構成として「iPhone DuoからMuse Voice繋いで、Muse VM上の
  irodori-cpuに喋らせる」と述べている。
  - 根拠: https://www.nitter.cf/k2wanko
- 「MuseGadgetSDK でiPhoneDuoをMuseのガジェットにするのがおもしろい」
  「iPhone のホームに Museのアニメーションするアバターを出せるように
  なった」という投稿が確認できる。
  - 根拠: https://www.nitter.cf/k2wanko

いずれにも、署名方法・導入経路（AltStore、TestFlight、Xcode直入れ等）
への言及はなかった。

## 調査方法と限界

- 対象投稿URLへの直接取得は、この環境では取得できなかった。
- Web検索で次のようなクエリを試したが、署名・導入方法に触れる
  本人の発言は見つからなかった:
  - `k2wanko コキチーズ Muse iPhone アプリ AltStore TestFlight 署名`
  - `"独自のiPhoneアプリです" "Muse Gadget SDK" k2wanko`
  - `k2wanko irodori-cpu iPhone Duo Muse Voice 独自アプリ`
  - `"k2wanko" "AltStore" OR "TestFlight" OR "Apple Developer"`
  - 投稿IDそのものでの検索（無関係な結果のみ）
- したがって「公開情報で分かる範囲では不明」が結論であり、
  本人がどこかで言及していないことの証明ではない。

## 混同しやすい他事例（本家の方法ではない）

検索で出てきた以下は別プロジェクトであり、コキチーズさんの
導入方法の根拠にはならない:

- **Pal Again**（exrector氏）: Muse Gadget SDKのSwift実装。
  App Store／TestFlightで配布されている。
  - https://github.com/exrector/muse-gadget-ios
- **Muse Gadgets Test**（公式SDKのサンプルアプリ）:
  Mac＋Xcodeで自前ビルドし、無料Apple ID（Personal Team）なら
  7日間動作する、とSDK側で説明されている。
  - https://github.com/facebookincubator/muse-gadget-sdk

## このプロジェクトへの含意

- 本家の方法が不明でも、本プロジェクトの経路
  （GitHub Actions未署名IPA＋AltStore Classic＋無料Apple ID＋7日更新）は
  独立に成立する。`docs/ALTSTORE-CHECKLIST.md` 参照。
- もし本人が有料Developer ProgramやMac＋Xcode直入れを使っていたとしても、
  Macなし・無料前提のこちらにそのまま適用はできない。
  逆に、本人がAltStoreを使っていたとしても、それはこちらの経路の
  裏付けにはなるが、必須条件ではない。
