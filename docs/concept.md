# agent_trail 構想：Rails向け BigQuery Agent Analytics gem

## 一言でいうと

RailsアプリのLLM呼び出しを、Googleの BigQuery Agent Analytics と同じ `agent_events` 形式でBigQueryに書き込むgemを作ります。Gemfileに1行足して初期設定を書けば、公式の分析SQLやSDKがRailsのログにもそのまま使えるようになる、というのがゴールです。

Goには公式プラグインがありますが、Rubyにはありません。Go・Railsが混在するECSの現場で、どちらのログも同じテーブル・同じSQLで見られるようにすることが、このgemの存在理由です。

## 背景

部品はそろっているのに、部品同士をつなぐところだけがない。これが今のRailsの状況です。

BigQuery Agent Analytics の公式プラグインは ADK 向けで、対応しているのは Python・Go・Java・Kotlin です（[ADKドキュメント](https://adk.dev/integrations/bigquery-agent-analytics/)）。ADKのRuby版はないので、Railsから公式の仕組みに乗る方法はありません。

一方で、使える部品はもうあります。

| 役割 | 既にあるもの |
| --- | --- |
| LLM呼び出しを捕まえる | RubyLLMはRailsでActiveSupport::Notificationsのイベントを自動で出す（[RubyLLM](https://rubyllm.com/instrumentation/)）。OpenTelemetryの計測gemもRubyLLM用とanthropic gem用がある |
| Claudeを呼ぶ | 公式のRuby SDK（`anthropic` gem、Ruby 3.2以上） |
| BigQueryに書く | 公式の`google-cloud-bigquery` gem。`insert_async`で行をまとめて送れる |
| 分析する | 公式の分析SDK（Python）、BigQueryのAI関数、ベクトル検索 |

足りないのは、「捕まえたイベントを`agent_events`の行に変え、正しい親子関係とIDを付けて、安全に送る」部分です。ここを各社が別々に書くと、項目の埋め方がバラばらになって公式の分析が効かなくなります。この部分をgemとして共通化します。

## 目的と、やらないこと

このgemは「記録する」ことだけに集中します。分析や画面は作らず、公式の分析の仕組みに任せます。

目的

- RailsのLLM呼び出しを、公式プラグインと区別がつかない形で`agent_events`に残す
- 導入をGemfile 1行と初期設定だけにする
- リクエストの速さを落とさない。書き込みに失敗してもアプリは止めない
- 個人情報を残さない設定を最初から用意する
- 指示書の版（`prompt_version`）を必ず記録し、改修の前後を比べられるようにする

やらないこと

- 分析用の画面やダッシュボード（BigQueryと公式の分析SDKを使う）
- プロンプトの管理や配信（必要ならLangfuseなどと併用する）
- LLMの呼び出しそのもの（RubyLLMやanthropic gemに任せる）
- 評価や採点の実行（BigQueryのAI関数や公式SDKで行う）

## 想定ユーザーと使われる場面

一番の対象は、AWS ECSでRailsを動かし、分析はすでにBigQueryでやっているチームです。

| 誰 | 状況 | このgemで得られるもの |
| --- | --- | --- |
| toCサービスのRailsチーム | GA4のデータをBigQueryに出している | AIとの会話と、その後の購入・離脱を同じ表で追える |
| 業務アプリ（BtoB SaaS）のRailsチーム | 顧客からAIの振る舞いを説明してほしいと言われる | いつ・誰の操作で・何が起きたかを、権限管理した上で残せる |
| GoとRailsが混在する組織 | Go側は公式プラグインを使える | 両方のログを同じテーブル・同じSQLで見られる |
| 個人開発のRailsエンジニア | 小さく始めて、あとで分析を足したい | 最初から分析しやすい形でログが貯まる |

典型的な使い方は次の3つです。

1. 指示書を直したあと、`prompt_version`ごとに成功率と費用を比べる
2. 失敗した会話をまとめて調べ、ユーザーの元の意図とのズレを探す
3. 機能別・ユーザー別にトークン費用を集計する

## このgemで回せるようになる業務

AI機能の「作って終わり」がなくなり、開発以外の部署も同じデータを見て動けるようになります。どれも、ログが`agent_events`の形でそろっているからできることです。

| 業務 | 主に担う人 | できるようになること |
| --- | --- | --- |
| 指示書のリリース判定 | 開発・PO | `prompt_version`ごとの成功率・費用・応答時間を比べ、新しい版を出すか戻すかを数字で決める |
| FAQ・ナレッジの補充 | CS | AIが答えられなかった質問をまとめて取り出し、足りない回答の候補にする |
| 顧客への説明・問い合わせ対応 | CS・カスタマーサクセス | 「AIがなぜこう答えたのか」を、会話単位で経緯ごと示せる |
| AI原価の把握と値付け | 企画・経営 | 機能別・顧客別のトークン費用が分かり、料金プランや利用上限の根拠にできる |
| AI機能の効果測定 | グロース・マーケティング | GA4のデータと突き合わせ、AIを使った人と使わなかった人で購入率や解約率を比べる |
| 障害の早期発見 | SRE・開発 | エラー率、途中で切れた応答、応答時間の悪化を監視し、モデルを替えたときの後退に気づく |
| 個人情報の定期チェック | 法務・情シス | マスキングが効いているかを、BigQueryのAI関数で定期的に確かめる |
| 全社のAI利用の可視化 | CTO・開発部門 | Goの公式プラグインやRust版のログと同じテーブルに入るので、サービスをまたいで利用状況を並べられる |

この中で一番効くのは、指示書のリリース判定です。今までは「なんとなく良くなった気がする」で出していた変更を、通常のリリースと同じように数字で判断できるようになります。

## 全体像

このgemはRailsアプリの中で動き、RubyLLMが出す通知を`agent_events`の行に変えてBigQueryに送ります。同じテーブルにはGoの公式プラグインやRust版も書き込めるので、分析は1か所にまとまります。

Rails側でやることは、会話のID・ユーザー・指示書の版を渡すことだけです。それ以外はこのgemが引き受けます。

## 機能一覧

最初の版は「RubyLLMを使うRailsアプリから、公式と同じ形でBigQueryに記録できる」ところまでに絞ります。

| 機能 | 中身 | 入れる時期 |
| --- | --- | --- |
| RubyLLMのイベント購読 | `chat.ruby_llm`、`tool_call.ruby_llm`などを受け取り、`LLM_REQUEST`・`LLM_RESPONSE`・`TOOL_STARTING`などに対応づける。`chat.ruby_llm`の1イベントからは、`LLM_REQUEST`と`LLM_RESPONSE`の2行を作る | 最初の版 |
| エージェント単位の記録 | `agent.ruby_llm`（`RubyLLM::Agent`の実行1回）を受け取り、`AGENT_STARTING`・`AGENT_COMPLETED`（失敗時は`AGENT_ERROR`）を書く。エージェントの中のモデル呼び出しとツール呼び出しはその子、サブエージェントは呼んだエージェントの子にする。子の行を書く時点で親が決まっている必要があるため、このイベントだけは開始時と終了時の両方で受け取る | 実装済み |
| スキーマ変換 | セッションID・ユーザーID・トークン数・所要時間・成否を`agent_events`の各列に入れる。所要時間の`latency_ms`は数値ではなくJSONで、`total_ms`と`time_to_first_token_ms`を持つ | 最初の版 |
| ActiveJobへの文脈の引き継ぎ | `with_context`で渡したセッションID・ユーザーID・`prompt_version`・トレースの情報を、そのブロックの中で積んだジョブに引き継ぐ。ジョブの中のLLM呼び出しも同じ会話の行として残る | 最初の版 |
| 計測のID管理 | `trace_id`・`span_id`・`parent_span_id`を振り、実行の親子関係を残す。`event_id`は再送しても変わらない値にする | 最初の版 |
| 非同期の書き込み | `google-cloud-bigquery`の`insert_async`でまとめて送る。失敗してもアプリは止めない | 最初の版 |
| テーブル作成タスク | `rails agent_trail:create_table`で、公式と同じパーティション・クラスタリングのテーブルを作る | 最初の版 |
| マスキングと切り詰め | 本文を残すかどうかを切り替え、メールアドレスなどを伏せ字にする。長すぎる本文は切って`is_truncated`を立てる | 最初の版 |
| `prompt_version`の付与 | 指示書の版を`attributes`に入れる。指定がないときは警告を出す | 最初の版 |
| anthropic gemに直接対応 | RubyLLMを使わずに公式SDKを呼ぶアプリにも対応する | 次の版 |
| ジョブ経由の送信 | SidekiqやSolid Queueを使って、プロセスが落ちてもログを失わないようにする | 次の版 |
| サンプリング | toCで件数が多いとき、一定の割合だけ記録する | 次の版 |
| OpenTelemetryからの取り込み | 既存のOpenTelemetry計測gemが出すspanを`agent_events`に変換する | その先 |
| Storage Write API（gRPC）対応 | 安い方の書き込み方式に切り替えられるようにする | その先 |

## 設計方針

一番大事にするのは、公式プラグインが書いた行とこのgemが書いた行を、分析する側から区別できないようにすることです。その上で、アプリの邪魔をしないことを優先します。

### スキーマは公式に合わせる

`agent_events`の列（`timestamp`、`event_id`、`event_type`、`agent`、`session_id`、`invocation_id`、`user_id`、`trace_id`、`span_id`、`parent_span_id`、`content`、`attributes`、`latency_ms`、`status`、`error_message`、`is_truncated`、`content_parts`）をそのまま使います。パーティションは日付ごと、クラスタリングは`event_type`・`agent`・`user_id`で、これも公式と同じです。公式のスキーマが変わったときに追いかけられるよう、gemの中にスキーマの版番号を持たせます。

公式と形をそろえるため、次の点は特に注意します。

- `latency_ms`は数値ではなくJSONの列です。`{"total_ms": …, "time_to_first_token_ms": …}`の形で入れます。RubyLLMのイベントは最初のチャンクまでの時間を持たないため、`time_to_first_token_ms`はストリーミングのブロックを`AgentTrail.stream`で包んだときだけ入ります。`chat.ruby_llm`の開始で時計を動かし、包んだブロックが最初のチャンクで止めます。
- 公式プラグインは、LLMへの1回の呼び出しを「送った」`LLM_REQUEST`と「返ってきた」`LLM_RESPONSE`の2行で残します。RubyLLMの`chat.ruby_llm`は呼び出しの終わりに1回だけ届くので、その1イベントから2行を作ります。

### アプリを止めない

- 書き込みは必ず非同期にし、リクエストの応答を待たせない
- BigQueryが落ちていても例外をアプリに伝えず、ログとメトリクスに残すだけにする
- バッファには上限を設け、あふれたら古いものから捨てる。捨てた件数は数えておく
- プロセス終了時には残りを送り切る。ECSのタスク停止時に届く終了シグナルを前提にする

### 認証は鍵ファイルを前提にしない

Googleの標準の認証の仕組み（Application Default Credentials）に任せます。ECSではWorkload Identity連携の設定ファイルを指定するだけで動くようにし、サービスアカウント鍵を配る使い方はREADMEでも勧めません。

ただし、`googleauth` 1.17.10 は、ECS/Fargateのタスクロールの認証情報に対応していません。そのため、`aws-sdk-core`の`Aws::ECSCredentials`でタスクロールの認証情報を取り、`AWS_ACCESS_KEY_ID`・`AWS_SECRET_ACCESS_KEY`・`AWS_SESSION_TOKEN`の環境変数に渡す橋渡しが必要です。認証情報には期限があるので、切れる前に取り直して渡し直します。この橋渡しをgemに入れるか、READMEで手順として示すかは、実装のときに決めます。

アプリに渡す権限は、行を書き込むことだけに絞ります。

- アプリ：テーブルに対する`bigquery.tables.updateData`と`bigquery.tables.get`だけを持つカスタムロール（本物のBigQueryで、`updateData`だけでは書き込みが`tables.get`で拒否されることを確かめた。この2つでは中身を読めないことも確かめた）。ストリーミング挿入はジョブを使わないので、`roles/bigquery.jobUser`は要りません。`roles/bigquery.dataEditor`はテーブルの中身を読み書き・削除できてしまうため、アプリが乗っ取られたときに記録済みの本文がすべて漏れます
- テーブルを作る人（`agent_trail:create_table`）：データセットに対する`roles/bigquery.dataEditor`。アプリとは別のアカウントで実行します
- 分析する人：テーブルの読み取り権限と、プロジェクトに対する`roles/bigquery.jobUser`

### 個人情報は「残さない」が初期値

プロンプトと応答の本文は、初期設定では残しません。トークン数や所要時間などの数値だけを残し、本文を残すには設定で明示的に有効にします。Claude Codeも同じ考え方で、本文は既定で伏せ字になります。有効にした場合も、マスキングの処理（正規表現かProc）を差し込めるようにします。

### Railsらしく使えること

Railtieで自動的に組み込み、設定はconfig/initializersの1ファイルに集めます。テスト環境では自動で送信を止め、RSpecやMinitestから「どんな行が作られたか」を確かめられるヘルパーを用意します。

## 使い方のイメージ

利用者が書くのは、Gemfileの1行、初期設定、それに「今の会話は誰のどのセッションか」を渡すブロックだけです。以下は構想段階のAPI案です。

```ruby
# Gemfile
gem "agent_trail"
```

```ruby
# config/initializers/agent_trail.rb
AgentTrail.configure do |c|
  c.project_id = ENV["GCP_PROJECT_ID"]
  c.dataset_id = "agent_logs"
  c.table_id   = "agent_events"   # 公式と同じ既定名
  c.agent_name = "support_bot"

  c.capture_content = false        # 本文は初期設定では残さない
  c.redact = ->(text) { text.gsub(/[\w.+-]+@[\w-]+\.[\w.]+/, "[email]") }
  c.sample_rate = 1.0
  c.enabled = !Rails.env.test?
end
```

```ruby
# app/controllers/chats_controller.rb
def create
  AgentTrail.with_context(
    session_id: params[:conversation_id],
    user_id: current_user.id,
    prompt_version: "support-v12"
  ) do
    @reply = RubyLLM.chat.with_instructions(SupportPrompt.text).ask(params[:message])
  end
end
```

テーブルは次のタスクで作ります。

```bash
bin/rails agent_trail:create_table
```

## 既存の選択肢との違い

既存のgemは「捕まえる」か「送る」の片方だけを担います。このgemはその間を埋め、行き先を`agent_events`に固定します。既存のgemと競合するのではなく、組み合わせて使う前提です。

| 選択肢 | 得意なこと | このgemが補うこと |
| --- | --- | --- |
| [langfuse-rb](https://rubygems.org/gems/langfuse-rb) | Langfuseへのトレース送信とプロンプト管理 | 行き先がLangfuseなので、BigQueryで業務データやGA4と突き合わせるには別の仕組みが要る |
| [opentelemetry-instrumentation-ruby\_llm](https://thoughtbot.com/blog/observability-for-your-llm-powered-apps-otel-instrumentation-for-rubyllm) | RubyLLMの呼び出しをOpenTelemetryの生成AI規約で取る | 規約はまだ正式版ではなく、`agent_events`とは形が違う。BigQueryへの変換は別に要る |
| [opentelemetry-instrumentation-anthropic](https://rubydoc.info/gems/opentelemetry-instrumentation-anthropic/0.2.1/file/README.md) | 公式anthropic gemの呼び出しを取る（コミュニティ保守） | 同上 |
| [google-cloud-bigquery](https://cloud.google.com/ruby/docs/reference/google-cloud-bigquery/latest/Google-Cloud-Bigquery-Table-AsyncInserter) | BigQueryへの書き込み。`insert_async`でまとめて送れる | 何をどの列に入れるかは利用者が決める必要がある。このgemは内部で`Table#insert`を使う（`insert_async`は障害時に送信待ちが際限なくたまるため、送信待ちの上限は自前で持つ） |
| [fluent-plugin-bigquery](https://www.rubydoc.info/gems/fluent-plugin-bigquery/0.4.1) | Fluentd経由でBigQueryに送る | アプリから切り離せるが、ログの形を整えるのはアプリ側。このgemの出力先の選択肢にできる |

Google公式にもRuby向けのプラグインはありません。ADKのRuby版が出た場合は、そちらへの移行手順を用意して役目を終えるつもりです。

## リスクと未決事項

最大のリスクは、公式のスキーマが変わり、このgemが書いた行が公式の分析で正しく読めなくなることです。実際に`event_id`は、古い版では空でした。

| リスク | 影響 | 対策 |
| --- | --- | --- |
| 公式スキーマの変更 | 公式の分析SQLやSDKが動かなくなる | スキーマの版を持ち、公式プラグインが書いた行と比べるテストをCIで回す |
| RubyLLMのイベント仕様の変更 | 一部の列が空になる | 対応するRubyLLMの版を明記し、変換部分をアダプターとして分ける |
| ストリーミング書き込みの費用 | toCの大量アクセスで請求が膨らむ。無料枠では使えない | サンプリングと、将来的には安い書き込み方式への切り替え |
| 個人情報の漏れ | 法的・信頼上の問題 | 本文を残さないのを初期値にし、マスキングを必ず通す |
| プロセス終了時の取りこぼし | デプロイのたびにログが少し欠ける | 終了時の送り切りと、次の版でのジョブ経由の送信 |

まだ決めていないこと

- 最初の版でanthropic gemにも対応するか、RubyLLMだけにするか
- `agent`列に入れる名前を、コントローラ名から自動で作るか、設定で渡すか

## 名前

名前は`agent_trail`に決めました。監査証跡（audit trail）のtrailで、AIエージェントの足取りを残すという意味です。用途が名前から分かり、海外の人にも意味が通じます。Googleのブランドガイドラインに従い、名前には「BigQuery」も「Google」も入れず、BigQueryとの関係はgemspecの説明とREADMEで次のように示します。

```text
Rails logger that writes LLM events compatible with the BigQuery Agent Analytics schema.
BigQuery is a trademark of Google LLC. This project is not affiliated with or endorsed by Google.
```

## 進め方

まずは自分のアプリで動かし、公式の分析がそのまま通ることを確かめてから公開します。各段階の「ここまでできたら次へ」を決めておきます。

1. **検証**：個人のRailsアプリにRubyLLMの通知を購読する小さなコードを入れ、`agent_events`に書き込む。公式の分析SDKでセッションの流れを組み直せたら次へ。
2. **gem化**：設定、Railtie、テーブル作成タスク、テストヘルパーを作る。公式プラグインが書いた行との比較テストがCIで通ったら次へ。
3. **社内利用**：ECS上の業務アプリ1つに入れる。Workload Identity連携で動いていて、個人情報が残らないことを法務・情シスと確認できたら次へ。
4. **公開**：RubyGemsに出し、アドベントカレンダーの記事からも紹介する。Rust＋Cloudflare版と同じテーブルに書けることを例として見せる。

## 出典

- [BigQuery Agent Analytics plugin for ADK（対応言語・テーブル定義）](https://adk.dev/integrations/bigquery-agent-analytics/)
- [BigQuery agent analytics（Google Cloud ドキュメント）](https://docs.cloud.google.com/bigquery/docs/bigquery-agent-analytics)
- [RubyLLM Instrumentation and Observability](https://rubyllm.com/instrumentation/)
- [OTel Instrumentation for RubyLLM（thoughtbot）](https://thoughtbot.com/blog/observability-for-your-llm-powered-apps-otel-instrumentation-for-rubyllm)
- [opentelemetry-instrumentation-anthropic](https://rubydoc.info/gems/opentelemetry-instrumentation-anthropic/0.2.1/file/README.md)
- [Anthropic Ruby SDK](https://platform.claude.com/docs/en/cli-sdks-libraries/sdks/ruby)
- [google-cloud-bigquery AsyncInserter](https://cloud.google.com/ruby/docs/reference/google-cloud-bigquery/latest/Google-Cloud-Bigquery-Table-AsyncInserter)
- [langfuse-rb](https://rubygems.org/gems/langfuse-rb)
- [fluent-plugin-bigquery](https://www.rubydoc.info/gems/fluent-plugin-bigquery/0.4.1)
- [Storage Write API（REST）](https://docs.cloud.google.com/bigquery/docs/write-api-rest)
- [Claude Code の監視（本文の既定の伏せ字）](https://code.claude.com/docs/ja/monitoring-usage)
