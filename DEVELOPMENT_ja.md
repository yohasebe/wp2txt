# WP2TXT 開発ガイド

このドキュメントはWP2TXTの開発者向けガイダンスを提供します。ユーザードキュメントは[README_ja.md](README_ja.md)を参照してください。

[English](DEVELOPMENT.md) | 日本語

## クイックスタート

```bash
# 依存関係をインストール
bundle install

# テストを実行
bundle exec rspec

# カバレッジ付きでテストを実行
bundle exec rspec  # カバレッジレポートは coverage/index.html
```

## アーキテクチャ概要

### 処理パイプライン

WP2TXTはWikipediaダンプを処理するためにストリーミングアーキテクチャを使用します：

```
入力 (bz2/xml) → StreamProcessor → Article Parser → OutputWriter → 出力ファイル
```

1. **StreamProcessor** (`lib/wp2txt.rb`): bz2を解凍しXMLページをストリーミング
2. **Article** (`lib/wp2txt/article.rb`): MediaWikiテキストを型付き要素にパース
3. **Utils** (`lib/wp2txt/utils.rb`): テキストフォーマットとクリーンアップ関数を提供
4. **OutputWriter** (`lib/wp2txt.rb`): テキストまたはJSON形式で出力を書き込み

### コアクラス

| クラス | ファイル | 目的 |
|--------|----------|------|
| `StreamProcessor` | `lib/wp2txt/stream_processor.rb` | 適応的バッファリングで圧縮ダンプからページをストリーミング |
| `Article` | `lib/wp2txt/article.rb` | MediaWikiマークアップをパース |
| `OutputWriter` | `lib/wp2txt.rb` | 出力ファイルローテーションを管理 |
| `DumpManager` | `lib/wp2txt/multistream.rb` | ダンプの版を選び、ファイルをダウンロードして照合 |
| `DumpSnapshot` | `lib/wp2txt/dump_snapshot.rb` | Wikimediaの`dumpstatus.json`による、完了したダンプの一つの版 |
| `StreamStore` | `lib/wp2txt/stream_store.rb` | 対象を絞った抽出で取得したダンプの範囲 |
| `MultistreamIndex` | `lib/wp2txt/multistream.rb` | ランダムアクセス用に記事をインデックス化 |
| `MultistreamReader` | `lib/wp2txt/multistream.rb` | 記事を読み、要求されたすべてのエントリの結果を報告 |
| `ExtractionRun` | `lib/wp2txt/extraction_run.rb` | 対象を絞った抽出の、題名ごとの結果、終了コード、マニフェスト |
| `SiteInfo` / `TitleNormalizer` | `lib/wp2txt/site_info.rb` | ウィキの名前空間と題名の規則 |
| `CategoryFetcher` | `lib/wp2txt/multistream.rb` | Wikipedia APIからカテゴリメンバーを一覧（すべて読めた場合だけ使う） |
| `MemoryMonitor` | `lib/wp2txt/memory_monitor.rb` | クロスプラットフォームメモリ監視 |
| `Bz2Validator` | `lib/wp2txt/bz2_validator.rb` | bz2ファイルの整合性を検証 |
| `CLI` | `lib/wp2txt/cli.rb` | コマンドラインオプションのパース |

### キャッシュクラス

| クラス | ファイル | 目的 |
|--------|----------|------|
| `GlobalDataCache` | `lib/wp2txt/global_data_cache.rb` | パース済みJSONデータファイルのSQLiteキャッシュ |
| `IndexCache` | `lib/wp2txt/index_cache.rb` | マルチストリームインデックスエントリのSQLiteキャッシュ |

### 要素タイプ

`Article`クラスはMediaWikiテキストを型付き要素にパースします：

| タイプ | 説明 |
|--------|------|
| `:mw_heading` | セクション見出し (`== タイトル ==`) |
| `:mw_paragraph` | 通常のテキスト段落 |
| `:mw_table` | Wikiテーブル (`{| ... |}`) |
| `:mw_quote` | ブロッククォート |
| `:mw_pre` | 整形済みテキスト |
| `:mw_unordered` | 順序なしリスト項目 |
| `:mw_ordered` | 順序付きリスト項目 |
| `:mw_definition` | 定義リスト項目 |
| `:mw_link` | 単一行リンク |
| `:mw_ml_link` | 複数行リンク |
| `:mw_redirect` | リダイレクトページ |
| `:mw_template` | テンプレート |
| `:mw_isolated_tag` | HTMLタグ |

### マーカーシステム

コンテンツタイプマーカーは特殊コンテンツ（math、codeなど）をプレースホルダーに置き換えます：

```ruby
# utils.rb内
MARKER_TYPES = %i[math code chem table score timeline graph ipa].freeze

# 処理フロー:
# 1. コンテンツ検出 → プレースホルダーに置換 («« MATH »»)
# 2. テキスト処理続行（プレースホルダーはクリーンアップから保護）
# 3. finalize_markers() がプレースホルダーを [MARKER] 形式に変換
```

### テンプレート展開

`TemplateExpander`クラス（`lib/wp2txt/template_expander.rb`）は一般的なWikipediaテンプレートを可読テキストに展開します：

| テンプレートタイプ | 例 | 出力 |
|--------------------|-----|------|
| 生年月日/没年月日 | `{{birth date|1990|5|15}}` | "May 15, 1990" |
| 単位変換 | `{{convert|100|km|mi}}` | "100 km"（書かれたとおり。換算値は計算しない） |
| 座標 | `{{coord|35|41|N|139|41|E}}` | "35°41′N 139°41′E" |
| 言語タグ | `{{lang|ja|日本語}}` | "日本語" |
| 仮名 | `{{nihongo|Tokyo|東京|Tōkyō}}` | "Tokyo (東京, Tōkyō)" |

テンプレート展開はデフォルトで有効です。`--no-expand-templates`または`expand_templates: false`で無効化できます。

引数は`TemplateArgs`（`lib/wp2txt/template_args.rb`）がMediaWikiと同じように読みます。設定でウィキを指定すると（`lang:`）、その版での表示が分かっているテンプレートは、まず`TemplatePatterns`が`lib/wp2txt/data/template_patterns.json`から表示します。引用と、規則で取り除くテンプレートは取り除いたままです。データは、各版のパーサーに、よく使われるテンプレートの表示を訊く保守用スクリプトで作ります：

```bash
bundle exec ruby scripts/fetch_template_patterns.rb            # すべての版
bundle exec ruby scripts/fetch_template_patterns.rb ja ko      # 一部の版（ほかの版は残す）
```

型は、表示された文字列に引数の枠を入れたものです（`"ドイツ語: {1}"`）。引数が一つまたは二つのときの変種（`p1`、`p2`）、言語コードの引数があるときのコードごとの型（`code_arg`、`by_code`）、名前のない引数の代わりに表示される名前付き引数（`replaces`）、空のときにテンプレートが別の引数で埋める引数（`fallback`）を持ちます。数を取るテンプレートは、学習した引数の数（`n`）を記録します。それより多い呼び出しや、最初が数でない呼び出しは、型がその表示を示さないので、ほかの規則に任せます。試したどの言語コードでも書かれたとおりに表示される引数は、コードではなく普通の引数です。どのコードでも何も変えない引数は、言語コードの書き方をしている場合（示す文字列の前にあり、ほかの引数がすべて表示される場合）に限ってコードとみなします。このとき型は、試した引数の数（`n`）と、別の表示になったり失敗したりしたコードがあれば型どおりに表示したコード（`codes`）を記録し、その形で、すべての引数があり、それらのコードのどれかを持つ呼び出しにだけ使います。それ以外の場合や、すでに見た呼び出しを型が別の表示にする場合は、ほかの形で試し、どれにも合わなければ未知とします。言語コードは数ではないので、コードの位置に数がある呼び出しにはコードの型を使いません。型が省く引数は表示を変えてはならず（日付として読める二組の数で試します）、変える場合は型を使いません。年だけを表示する日付テンプレートでは、残りが落ちるためです。テンプレート名の数字の並びにない固有の数字（どの文字体系でも）を持つ型（学習した日の日付、画像の大きさ）は使いません。`{{2e|voix}}`のように名前にある数字は、呼び出しに書かれています。読者に隠された文字列（`display:none`）と、編集プレビューでだけ出る警告は、型に含めません。波括弧を含む表示は、枠と読まれるので型にしません。試したどの引数でも、引数を一つも表示しないブロックだけで表示されるテンプレートは、空の型として記録します。ブロックが引数を表示するもの（リスト、中央寄せの行）や、何も表示しなかったものは未知とします。書かれた文字列を持つか、ほかの引数では文字列を表示しうるためです。名前付き引数は名前ごとに学びます。テンプレートのソースが読む名前（`{{{name|...}}}`）とTemplateDataに記された名前に、`label`、`lt`、`text`を加えた最大40個を、型を学んだ呼び出しに、目印、`y`、`no`のそれぞれ単独で与えます。どれでも表示を変えない名前は何も変えません（`ignores`）。目印が表示される名前は表示されます（`shows`）。名前のない引数の代わりに表示されるか（`replaces`）、独自の型を持ちます（`with`。`y`、数を取る引数では数も、同じ位置に表示される場合）。目印と`y`で同じように表示を変え、`no`でも同じように変えるか何も変えない名前も独自の型を持ち、何も変えない値（`no`と、`n`、`NO`、`No`、`false`、`0`、`off`のうち何も変えないもの）はオフと読みます（`off`）。続いて、すべての名前を一度に、名前のない引数ありとなしで与えます（失敗したら、何も変えなかった名前を一つずつ単独で与えます）。そこで表示された名前は、ほかの名前と並べたときだけ表示されるものとして、表示されるとみなします。呼び出しは、名前付き引数が何も変えないか、引数の代わりに立つか（引数ごとに最初に与えられたもの）、オフと読まれるか、未知である場合は型で表示します。ほかに既知の名前を与えず、その名前で学んだ型が呼び出し自身の型の引数を保ち（名前付き引数をその位置に表示する場合を除く）、呼び出しが空にした引数に文字列が接しない場合は、その名前で学んだ型で表示します。それ以外は、呼び出しの型に続けて、テンプレートが表示する名前付き引数のうち語か数を含む値を、呼び出しの順に一度ずつ表示します。ブロックのマーカー（`[INFOBOX]`、`[REFERENCES]`）で表すテンプレートのうち、型が何も表示しないものはマーカーに任せます。値は、本文がすでにそれを表示していれば表示済みとみなします（リンクは表示される文字列として読みます）。n個の引数から学んだコードの型は、未知の名前付き引数を持つ呼び出しには使いません。既知でも規則で扱うものでもないテンプレートはクリーナーに任せ、クリーナーは最初の名前のない引数を残します（別の引数の前にある言語コードは飛ばします）。テンプレートが表示するものの「=」は、format_wikiが終わるまで置き換え文字で保ち、外側のテンプレートが引数名の区切りと読まないようにします。全体の実行には、毎秒1リクエストで数時間かかります。

### マジックワード展開

`MagicWordExpander`クラス（`lib/wp2txt/magic_words.rb`）はMediaWikiマジックワードを実際の値に展開します：

| カテゴリ | マジックワード | 例 |
|----------|----------------|-----|
| ページ文脈 | `PAGENAME`, `FULLPAGENAME`, `BASEPAGENAME`, `ROOTPAGENAME`, `SUBPAGENAME`, `NAMESPACE`, `TALKPAGENAME` | `{{PAGENAME}}` → "記事タイトル" |
| 日時 | `CURRENTYEAR`, `CURRENTMONTH`, `CURRENTDAY`, `CURRENTDAYNAME`, `CURRENTTIME`, `CURRENTTIMESTAMP` | `{{CURRENTYEAR}}` → "2024" |
| 文字列関数 | `lc`, `uc`, `lcfirst`, `ucfirst`, `urlencode`, `anchorencode`, `padleft`, `padright` | `{{uc:hello}}` → "HELLO" |
| パーサー関数 | `#titleparts` | `{{#titleparts:A/B/C\|2}}` → "A/B" |

マジックワードは`format_wiki()`パイプラインの早い段階で、configにtitleが指定されている場合に展開されます：

```ruby
result = format_wiki(text, title: "記事名", dump_date: Time.now)
```

## キャッシングインフラストラクチャ

WP2TXTはSQLiteベースのキャッシュを使用して、繰り返し実行時のパフォーマンスを向上させています。すべてのキャッシュは `~/.wp2txt/cache/` に保存されます。

### GlobalDataCache

パース済みJSONデータファイル（テンプレート、MediaWikiエイリアス、HTMLエンティティ）をキャッシュし、パースのオーバーヘッドを削減：

```ruby
# 自動 - データ読み込みメソッドは透過的にキャッシュを使用
data = Wp2txt.load_mediawiki_data  # 有効であればキャッシュを使用

# 手動キャッシュ操作
Wp2txt::GlobalDataCache.clear!     # キャッシュをすべてクリア
Wp2txt::GlobalDataCache.stats      # キャッシュ統計を取得
```

キャッシュ検証：ソースファイルの変更時刻とサイズをチェックします。ソースファイルが変更されると自動的にキャッシュは無効化されます。

### IndexCache

パース済みマルチストリームインデックスエントリをキャッシュし、記事の高速検索を実現：

```ruby
cache = Wp2txt::IndexCache.new("/path/to/index.txt", cache_dir: "/path/to/cache")

# キャッシュの有効性を確認
cache.valid?  # キャッシュが存在しソースファイルと一致する場合 true

# インデックスファイルから1行ずつ一時ファイルに作り、置き換える
cache.build!

# バッチ検索
results = cache.find_by_titles(["記事1", "記事2"])
results = cache.find_by_ids([12345])
```

### キャッシュの場所

すべてのキャッシュは `~/.wp2txt/cache/` に保存されます：

```
~/.wp2txt/cache/
├── global_data.sqlite3                          # GlobalDataCache
├── enwiki-<date>-multistream-index.txt.bz2      # 使用中の版のファイル（ハードリンク）
├── enwiki-<date>-multistream-index.txt_*.sqlite3  # IndexCache（インデックスファイルごと）
└── enwiki-<date>-<snapshot>/                    # ダンプの一つの版
    ├── dumpstatus.json
    ├── <公式のファイル名>                         # 照合済みのファイル（ハードリンク）
    └── streams/                                 # StreamStoreの範囲
```

## テストシステム

### テスト構造

```
spec/
├── spec_helper.rb          # RSpec設定
├── article_spec.rb         # 記事パーステスト
├── utils_spec.rb           # テキスト処理テスト
├── markers_spec.rb         # マーカー機能テスト
├── auto_download_spec.rb   # CLIとダウンロードテスト
├── multilingual_spec.rb    # 言語固有テスト
├── streaming_spec.rb       # ストリーミングアーキテクチャテスト
└── testdata/               # 静的テストデータ
```

### テストの実行

```bash
# 全テストを実行
bundle exec rspec

# 特定のテストファイルを実行
bundle exec rspec spec/utils_spec.rb

# ドキュメント形式で実行
bundle exec rspec --format documentation

# 行番号で特定のテストを実行
bundle exec rspec spec/utils_spec.rb:42
```

## マルチストリームサポート

WP2TXTは効率的な記事抽出のためにWikipediaのマルチストリーム形式をサポートしています。

### マルチストリームの仕組み

1. **インデックスファイル** (`-multistream-index.txt.bz2`): 記事タイトルをバイトオフセットにマッピング
2. **マルチストリームファイル** (`-multistream.xml.bz2`): 連結されたbz2ストリーム

### 記事の読み取り

`MultistreamReader#each_entry_result`は、要求されたすべてのエントリについて結果を報告し、黙って欠けることがないようにします：

```ruby
reader = MultistreamReader.new(multistream_path, index)
reader.each_entry_result(entries, num_processes: 4) do |entry, page, error|
  # page: 読んだページ（ns、redirect、text_availableを持つ）。範囲にそのページが無ければnil
  # error: 範囲を読めなかったときの { reason:, message: }
end
```

エントリはストリームオフセットでまとめるので、各bz2ストリームは一度だけ解凍します。最後まで解凍できないストリームは、短くなったページを返さず`StreamError`を発生させます。

### ダンプの版と部分ダウンロード

`DumpManager`は一つの`DumpSnapshot`を使います。`dump_date:`で指定した日付、なければ完了した最新の版（ネットワークでの確認は`dump_expiry_days`ごとに最大1回）、オフラインならキャッシュにある最新の版です。すべてのファイルを、その版の`dumpstatus.json`にあるサイズとSHA-1で照合し、`<cache>/<lang>wiki-<date>-<snapshot>/`にハードリンクで保存します。

対象を絞った抽出では、ダンプの必要な範囲だけを取得します：

```ruby
manager = DumpManager.new("ja")
store = manager.fetch_streams([[offset, end_offset]])  # HTTPのRange要求、同時に最大2つ
```

各範囲は`StreamStore`に、バイト範囲とSHA-1を名前にした個別のファイルとして、最後まで解凍できた場合だけ保存します。取得できなかった範囲は保存せず、読もうとすると`StreamUnavailableError`を発生させます。

### 記事抽出フロー

1. ダンプの版を選び、そのインデックスをダウンロード
2. インデックスキャッシュ（SQLite）をインデックスファイルごとに一度だけ作成
3. 要求された題名をウィキのサイト情報で正規化して検索
4. 転送を1段階たどる
5. 記事を含む範囲を取得
6. すべてのエントリを読み、結果を`ExtractionRun`に記録
7. 出力ファイルとマニフェストをまとめて公開

## メモリ管理

WP2TXTには大規模ダンプ処理のための適応型メモリ管理が含まれています：

### MemoryMonitor

`lib/wp2txt/memory_monitor.rb`でのクロスプラットフォームメモリ監視：

```ruby
# 現在のメモリ使用量を確認
stats = Wp2txt::MemoryMonitor.memory_stats
# => { current: 256000000, available: 8000000000, ... }

# 利用可能メモリに基づく最適バッファサイズを取得
buffer_size = Wp2txt::MemoryMonitor.optimal_buffer_size
# => 10485760 (10 MB)

# メモリが少ない場合GCをトリガー
Wp2txt::MemoryMonitor.gc_if_needed
```

### StreamProcessorの適応的バッファリング

`StreamProcessor`はバッファサイズを動的に調整します：

```ruby
processor = Wp2txt::StreamProcessor.new(input_path, adaptive_buffer: true)
processor.each_page { |title, text| ... }

# 処理統計を監視
processor.stats
# => { pages_processed: 1000, bytes_read: 50000000, buffer_size: 10485760, ... }
```

## bz2検証

`Bz2Validator`モジュールは処理前にbz2ファイルを検証します：

```ruby
# 完全検証（ヘッダー + 解凍テスト）
result = Wp2txt::Bz2Validator.validate("/path/to/file.bz2")
result.valid?      # => true/false
result.error_type  # => :invalid_magic, :too_small など
result.message     # => "Invalid bz2 header..."

# クイック検証（ヘッダーのみ）
result = Wp2txt::Bz2Validator.validate_quick("/path/to/file.bz2")

# ファイル情報を取得
info = Wp2txt::Bz2Validator.file_info("/path/to/file.bz2")
# => { path: "...", size: 1000000, valid_header: true, version: "h", block_size: 9, ... }
```

## 新機能の追加

### 新しいマーカータイプの追加

1. `lib/wp2txt/utils.rb`の`MARKER_TYPES`に追加
2. `apply_markers()`に検出パターンを追加
3. `spec/markers_spec.rb`にテストを追加

### 新しいCLIオプションの追加

1. `lib/wp2txt/cli.rb`にオプション定義を追加
2. `validate_options!()`にバリデーションを追加
3. `bin/wp2txt`でオプションを処理
4. `spec/auto_download_spec.rb`にテストを追加
5. README.mdを更新

### 言語サポートの追加

1. カテゴリキーワード: `data/language_categories.json`
2. リダイレクトキーワード: `data/language_redirects.json`
3. スクリプト: `scripts/generate_language_data.rb`

## ドキュメンテーション

利用者向け文書（README, README_ja, CHANGELOG, docs/）には、利用者が観測できることと
利用者が取るべき行動だけを書く — コードが内部でどう動くか、なぜそう設計したかは書かない。
実装の詳細は本ファイルとコードコメントに、設計の理由づけは公開リポジトリの外に置く。
docs/INDEXES.md の MCP ツール表は spec/docs_sync_spec.rb が実際のサーバー表面と照合する。

## コードスタイル

- Ruby 2.6+互換性
- フローズンストリングリテラル (`# frozen_string_literal: true`)
- RuboCop設定は`.rubocop.yml`
- 全体でUTF-8エンコーディング

## 追跡するファイル

追跡するファイルはすべて `scripts/tracked_paths.allow` のどれかの行に合い、各行もどれかの
追跡ファイルに合う必要がある。gem は `git ls-files` から作られるので、コミットは公開の第一歩になる。

```bash
ruby scripts/check_tracked_paths.rb               # index（次のコミットの中身）を検査
ruby scripts/check_tracked_paths.rb --tree HEAD   # コミットを、その中の許可リストで検査
ln -s ../../scripts/pre-push .git/hooks/pre-push  # push する各コミットを送信前に検査
```

CI も最初にこの検査を走らせる。新しいファイルを追跡するときは、その場所と種類を表す
最も狭い行を足し（Markdown は 1 本ずつ名前で書く）、許可リストも一緒にステージする。

## Docker

Dockerイメージのビルドとプッシュ：

```bash
rake check_image   # 最新のコミットのクリーンな複製からビルドし、CI と同じゲートを走らせる
```

## リリースプロセス

1. `lib/wp2txt/version.rb`のバージョンを更新
2. CHANGELOG.mdを更新
3. フルテストスイートを実行: `bundle exec rspec`
4. gemをビルド: `gem build wp2txt.gemspec`
5. RubyGemsにプッシュ: `gem push wp2txt-*.gem`
6. `v*` タグをプッシュ — GitHub Actions がビルド・検証・公開を行う
7. GitHubリリースを作成

## 便利なリンク

- [MediaWikiマークアップリファレンス](https://www.mediawiki.org/wiki/Help:Formatting)
- [Wikipediaダンプダウンロード](https://dumps.wikimedia.org/)
- [マルチストリーム形式](https://meta.wikimedia.org/wiki/Data_dumps/FAQ#Why_are_there_multiple_files_for_a_single_dump?)
