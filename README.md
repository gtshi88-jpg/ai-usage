# AI Usage Widget

Claude Code と Codex の使用量を macOS ウィジェットとメニューバーに表示するアプリ。

## 構成

- **AIUsage.app**(メニューバー常駐)— 60秒ごとにローカルログを集計し、
  `~/Library/Application Support/AIUsageWidget/usage.json` に書き出してウィジェットを更新
- **AIUsageWidget.appex**(WidgetKit)— スナップショットを読んで表示(small / medium)

## データソース

| ソース | 場所 | 取れるもの |
|---|---|---|
| Claude プラン使用量 | `GET https://api.anthropic.com/api/oauth/usage` | **公式の使用率%**(5時間制限・週次全モデル・週次スコープ[Fable等]、リセット時刻)。`/status` パネルと同じ値 |
| Claude トークン量 | `~/.claude/projects/**/*.jsonl` | モデル別トークン数 → 今日の使用量・推定コスト(補助情報) |
| Codex レート制限 | `codex app-server` の JSON-RPC `account/rateLimits/read` | **公式の使用率%**(`/status` と同じ最新値) |
| Codex トークン量 | `~/.codex/sessions/YYYY/MM/DD/*.jsonl` | 今日のトークン数(+ app-server が失敗した時の % フォールバック) |

- Claude の使用率% は Claude Code の `/status` が叩くのと同じエンドポイントから取得する。
- 認証は macOS Keychain の `Claude Code-credentials`(account はユーザ名)にある OAuth トークン。
  **アクセストークンの有効期間は約8時間**で、期限切れなら
  `POST https://api.anthropic.com/v1/oauth/token`(grant_type=refresh_token,
  client_id=`9d1c250a-e61b-44d9-88ed-5944d1962f5e`)で自動更新し、Keychain に書き戻す。
- 取得に失敗した時は前回値を保持しつつ `lastError` / `fetchedAt` を使って
  **「古い値である」ことを UI に必ず出す**(⚠︎ 表示)。黙って古い値を最新に見せない。

## ビルド

```sh
brew install xcodegen   # 初回のみ
xcodegen generate
xcodebuild -project AIUsage.xcodeproj -scheme AIUsage -configuration Release build SYMROOT=build
cp -R build/Release/AIUsage.app /Applications/
open /Applications/AIUsage.app
```

## セットアップ

1. `AIUsage.app` を起動(メニューバーに `C $12.34 · X 42%` のような表示が出る)
2. デスクトップを右クリック →「ウィジェットを編集」→「AI Usage」を検索して追加
3. ログイン時に自動起動させる場合: システム設定 → 一般 → ログイン項目 に AIUsage を追加

## ハマりどころ(重要)

1. **OAuth トークンは約8時間で失効する**。Keychain のトークンを更新するのは Claude Code の
   **CLI 版**で、**Desktop 版は別の認証を使う**ため、CLI をしばらく起動しないと失効したまま。
   → アプリ側で refresh する([TokenStore.swift](Shared/TokenStore.swift))。
2. **refresh すると refresh token がローテートされる**。書き戻しに失敗すると CLI のログインが
   切れるため、失敗時は `recovered-credentials.json` に退避してからエラーにする。
   Keychain の JSON には `mcpOAuth` / `organizationUuid` も入っているので**全体を保持**すること。
3. **Cloudflare が既定の User-Agent を弾く**(HTTP 403 / error code 1010)。
   `claude-cli/...` を明示的に付ける。
4. **WidgetKit の再描画予算は約 40〜70 回/日**。`reloadAllTimelines()` を高頻度で呼ぶと
   予算切れでウィジェットが**完全に凍結**する。→ 表示値が実際に変化した時だけ呼ぶ。
5. **失効トークンで usage を叩くと 401 ではなく 429 が返る**。401/403 だけを認証エラー扱いに
   すると、古い値を「最新」として表示し続けてしまう。
6. **Codex の % はログから読むと必ず古くなる**。ログの rate_limits は「最後に Codex を実行した
   時点」の値でしかない。**`codex app-server` の JSON-RPC `account/rateLimits/read` を叩けば
   いつでも最新値が取れる**([CodexAppServer.swift](Shared/CodexAppServer.swift))。
   - 本来のエンドポイントは `https://chatgpt.com/backend-api/codex/usage` だが、
     **Cloudflare が TLS 指紋でボット判定する**ため curl / URLSession からは
     ヘッダーを揃えても 403。Codex 自身の HTTP クライアントに取らせるのが唯一の解。
   - GUI アプリの PATH は最小限なので `which codex` は使えない。npm 版の `codex` は
     node スクリプトなので、**node 不要の vendored バイナリ**
     (`~/.local/share/fnm/.../@openai/codex-darwin-arm64/vendor/*/bin/codex`)を直接叩く。
7. **Codex の `primary` / `secondary` は枠の種類ではなく単なる並び順**。
   2026-07 に primary が 5時間枠(window_minutes=300)から**週間枠(10080)に変わり**、
   secondary が null になった実績がある。ラベルは必ず `window_minutes` から導出すること
   (決め打ちすると「週間 82%」を「5時間 82%」と誤表示する)。

## 実装メモ

- ログは最大100MB超なので、チャンク読み+前回パース位置のキャッシュで差分パースする
  ([JSONLScanner.swift](Shared/JSONLScanner.swift))
- Claude のログは同一メッセージが複数行記録されるため `message.id + requestId` で重複排除
- ウィジェットはサンドボックス化されているため、
  `com.apple.security.temporary-exception.files.home-relative-path.read-only` で
  スナップショットディレクトリのみ読み取り許可
- ネットワークアクセス・Keychain 読み取りはメニューバーアプリ側でのみ行い、
  ウィジェットはスナップショット JSON を読むだけ(サンドボックス制約を回避)
- 署名はアドホック(`CODE_SIGN_IDENTITY: "-"`)。ローカル利用専用
