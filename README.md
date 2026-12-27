# NoForcedAds 0.2.0（試作）

TrollFoolsでゲームに注入する、強制広告だけを止めるdylibの試作。

## 対象
- 全画面の強制広告（インタースティシャル）: AdMob / AppLovin MAX / ironSource・LevelPlay / Meta Audience Network / Xandr の既知クラス
- バナー広告: 上記SDKのバナービューを非表示（読み込み自体も止めるものを含む）

## 対象外（意図的に触らない）
- 報酬広告（GADRewardedAd / MARewardedAd / LPMRewardedAd など）
- UnityAdsの `show:placementId:` のような、強制と報酬で共通の表示API
- 課金・プレミアム解放、広告の早送り・視聴したことにする処理
- Xのプロモーション投稿

## 使い方
1. TrollFoolsで対象ゲームを選び、`NoForcedAds_0.2.0.dylib` をInjectする
2. ゲームを起動すると右上に「広告OFF」ボタンが出る（広告抑制中）
3. タップで「広告ON」（通常表示）⇄「広告OFF」を切り替え。ドラッグで移動できる
4. 長押しで診断画面（検出したSDK、止めた広告数、フック数）を表示
5. おかしくなったらTrollFoolsのManageからプラグインを外す

設定は注入先ゲームごとに保存される。

## 前提と注意
- iOS 17.0 + TrollStore + TrollFools が前提
- 注入できるゲームはTrollFoolsの対象条件（削除できるシステムアプリ／復号済み／未暗号化dylibを持つApp Storeアプリ）を満たすものだけ
- オンライン対戦ゲームやアカウントが大事なゲームでは使わない（注入検出・BANの可能性、未検証）
- ゲーム更新で注入が消えたり、SDK更新で効かなくなったりする
- 広告を止めるとゲームが待ち状態で詰まる場合がある。その場合はボタンで「広告ON」に戻して報告してほしい
- 実機未検証。まず広告がうっとうしいオフライン寄りのゲーム1つで試すこと

## ビルド
`bash build.sh`（Linux: clang + ld64.lld / macOS: Xcode clang）

## 0.2.0の変更
- 0.1.0でゲームが起動しない報告があり、初期化を起動後へ遅らせ、通常のLC_LOAD_DYLIB形式でリンクし直した
- 切り分け用に何もしない `NoForcedAdsEmpty_0.2.0.dylib` を同梱。これでも起動しない場合は注入経路・対象ゲーム側の問題

## 0.2.0の変更
- ボタン表示を「広告OFF/ON」から「抑制中／抑制OFF」に変更（抑制中＝広告を止めている状態）

## 0.2.0の変更
- 最新形式・SDKを追加: AdMob/AppLovin/PangleのApp Open広告、Pangle（PAGLInterstitialAd）、Chartboost（CHBInterstitial/CHBBanner）、InMobi（IMInterstitial/IMBanner）、nend（NADInterstitial/NADView）、MAInterstitialAd showAdForPlacement:
- バナー走査と診断の検出リストにも上記＋Mintegral（MTGSDK）・Liftoff/Vungle（VungleSDK）を追加。Mintegral/Vungleは表示APIが報酬と共通・クラス名未確定のため検出のみでフックなし
- 報酬広告クラスは引き続き触らない
