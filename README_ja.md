<img src='https://raw.githubusercontent.com/yohasebe/wp2txt/master/image/wp2txt-logo.svg' width="400" />

Wikipediaダンプファイルからテキストコンテンツとカテゴリデータを抽出するコマンドラインツールキット

[English](README.md) | 日本語

## クイックスタート

```bash
# インストール
gem install wp2txt

# 日本語Wikipediaからテキストを抽出（自動ダウンロード）
wp2txt --lang=ja -o ./output

# 特定の記事を抽出
wp2txt --lang=ja --articles="東京,京都" -o ./articles

# カテゴリから記事を抽出
wp2txt --lang=ja --from-category="日本の都市" -o ./cities
```

## 概要

WP2TXTはWikipediaダンプファイルからプレーンテキストとカテゴリ情報を抽出します。XMLダンプ（bzip2圧縮）を処理し、MediaWikiマークアップを除去して、コーパス言語学やテキストマイニングなどの研究に適したクリーンなテキストを出力します。

## 主な機能

- **自動ダウンロード** - 言語コード指定でダンプを自動ダウンロード
- **タイトル指定抽出** - フルダンプをダウンロードせずに特定記事を抽出
- **カテゴリベース抽出** - 特定のWikipediaカテゴリから全記事を抽出
- **カテゴリメタデータ抽出** - 記事のカテゴリ情報を出力に保持
- **テンプレート展開** - 日付・単位・座標などの一般的なテンプレートを可読テキストに変換
- **多言語対応** - 350以上のWikipedia言語でカテゴリ・リダイレクトを検出
- **ストリーミング処理** - 中間ファイルなしで大規模ダンプを処理
- **JSON出力** - データパイプライン向けの機械可読JSONL形式
- **オフライン研究索引** - カテゴリ・節見出し・全文に対する悉皆的・版固定クエリ、言語間リンクによる言語版横断SQL
- **MCPサーバー** - ローカルダンプをLLMエージェント（Claude、ChatGPT、Gemini、ローカルモデル）に公開

## ユースケース

wp2txtは以下の用途に適しています：

- カテゴリ情報を活用した分野別コーパスの構築
- トピック領域を横断した比較言語研究
- NLPタスク向けのメタデータ付きWikipediaテキスト抽出
- 並行カテゴリ構造を利用した対照言語研究
- 版固定のRAG知識ベース・LLM評価データセット
- web検索では原理的に不可能な悉皆的言明（「このカテゴリのどの記事にもXへの言及がない」）

## データアクセス

wp2txtは[公式Wikipediaダンプファイル](https://meta.wikimedia.org/wiki/Data_dumps)を使用します。これはバルクデータアクセスの推奨方法であり、Wikimediaのインフラガイドラインに準拠しています。

## インストール

### wp2txtのインストール

    $ gem install wp2txt

### システム要件

WP2TXTは`bz2`ファイルを解凍するために、以下のコマンドのいずれかが必要です：

- `lbzip2`（推奨 - 複数CPUコアを使用）
- `pbzip2`
- `bzip2`（ほとんどのシステムにプリインストール済み）

macOS（Homebrew）：

    $ brew install lbzip2

Windows：[Bzip2 for Windows](http://gnuwin32.sourceforge.net/packages/bzip2.htm)をインストールしてPATHに追加。

### Docker（代替方法）

```shell
docker run -it -v /path/to/localdata:/data ghcr.io/yohasebe/wp2txt
```

`wp2txt`コマンドはコンテナ内で使用可能です。入出力には`/data`ディレクトリを使用してください。

イメージはGitHub Container Registry（`ghcr.io/yohasebe/wp2txt`）で公開されています。旧 Docker Hub リポジトリは削除済みです — GHCR から pull してください。

## 基本的な使い方

### 自動ダウンロードと処理（推奨）

    $ wp2txt --lang=ja -o ./text

日本語Wikipediaダンプを自動的にダウンロードし、プレーンテキストを抽出します。ダウンロードは`~/.wp2txt/cache/`にキャッシュされます。

### タイトルで特定記事を抽出

    $ wp2txt --lang=ja --articles="認知言語学,生成文法" -o ./articles

インデックスファイルと、指定した記事を含むダンプの部分だけをダウンロードします。記事がダンプのどこにあっても数メガバイトで済み、取得した部分は次回以降のためにキャッシュに残ります。

タイトルはWikipediaの書き方どおりに照合します。アンダースコア、先頭の小文字、英語または各言語の名前空間接頭辞を受け付けます。リダイレクトは一段たどり、その記事を指定したタイトルで書き出します。`--no-follow-redirects` を付けるとリダイレクトのページそのものを抽出します。カンマを含むタイトルは、1行に1つずつファイルに書いて渡します：

    $ wp2txt --lang=ja --articles-file=titles.txt -o ./articles

### カテゴリから記事を抽出

    $ wp2txt --lang=ja --from-category="日本の都市" -o ./cities

`--depth`でサブカテゴリを含める：

    $ wp2txt --lang=ja --from-category="日本の都市" --depth=2 -o ./cities

ダウンロードせずにプレビュー（記事数を表示）：

    $ wp2txt --lang=ja --from-category="日本の都市" --dry-run

カテゴリの一覧を最後まで取得できなかったときは抽出を中止します。`--allow-incomplete-category` を付けると取得できた分を抽出し、一覧が不完全だったことをマニフェストに記録します。

### 記事・カテゴリ指定の抽出結果

`--articles`、`--articles-file`、`--from-category` では、指定したタイトルはそれぞれ「書き出し」「`--skip-empty` による省略」「理由つきの失敗」のいずれかで終わります。終了コードでどれだったかが分かります：

| 終了コード | 意味 |
|-----------|------|
| 0 | 指定したタイトルはすべて書き出しまたは省略 |
| 2 | 一部のタイトルが失敗し、残りは書き出し |
| 1 | 何も書き出せなかった、または途中で止まった |

出力ファイルの隣にマニフェストを書き出します（日本語版の `--articles` なら `jawiki_articles.manifest.json`、`--from-category` では `articles` の代わりにカテゴリ名）。使ったダンプの版（`source`）、指定した各タイトルの結果（`requests`、見つかったタイトルを含む）、件数、書き出したファイルを記録します。別のタイトルですでに書き出した記事に行き着いたタイトルには `same_as` でそのタイトルを示し、`records` は記事を1件ずつ数えます：

```json
{
  "run_id": "…",
  "wp2txt_version": "2.5.0",
  "template_patterns": "…",
  "exit_code": 2,
  "source": {"lang": "ja", "date": "20261101", "snapshot": "…", "chosen": "recent"},
  "counts": {"requested": 3, "located": 2, "retrieved": 2, "written": 2, "records": 2, "skipped_empty": 0, "failed": 1},
  "requests": [
    {"requested_title": "東京", "status": "written", "title": "東京"},
    {"requested_title": "京都", "status": "written", "title": "京都"},
    {"requested_title": "存在しないページ", "status": "failed", "reason": "not_found"}
  ],
  "output_files": ["jawiki_articles.txt"]
}
```

失敗の理由: `not_found`（ダンプにそのタイトルがない）、`redirect_unresolved`（リダイレクト先がない、さらにリダイレクト、または別のウィキ）、`text_unavailable`（ダンプにそのページの本文がない）、`truncated` と `stream_unavailable`（そのページを含むダンプの部分を読めない、または取得できない）、`index_mismatch` と `identity_mismatch`（索引とダンプが食い違う）。同じ出力先で再実行すると、前回のマニフェストに載っているファイルを置き換えます。失敗した実行はマニフェストを残しません。

### ローカルダンプファイルを処理

    $ wp2txt -i ./jawiki-20220801-pages-articles.xml.bz2 -o ./text

### その他の抽出モード

    # カテゴリ情報のみ（タイトル + カテゴリ）
    $ wp2txt -g --lang=ja -o ./category

    # サマリーのみ（タイトル + カテゴリ + 冒頭段落）
    $ wp2txt -s --lang=ja -o ./summary

    # メタデータのみ（タイトル + セクション見出し + カテゴリ）
    $ wp2txt -M --lang=ja --format json -o ./metadata

    # 特定記事から特定セクションを抽出（高速）
    # セクション名は大文字小文字を区別しません。エイリアスマッチングもデフォルトで有効です
    $ wp2txt --lang=ja --articles="東京" --sections="summary,概要,歴史" --format json -o ./sections

    # カテゴリ内の記事から特定セクションを抽出（中速）
    $ wp2txt --lang=ja --from-category="日本の都市" --sections="summary,概要,歴史" --format json -o ./sections

    # フルダンプから特定セクションを抽出（低速 - 全記事を処理）
    $ wp2txt --lang=ja --sections="summary,概要,歴史,関連項目" --format json -o ./sections

    # セクション見出しの統計（抽出前のセクション名の調査に便利）
    $ wp2txt --lang=ja --section-stats -o ./stats

    # JSON/JSONL出力
    $ wp2txt --format json --lang=ja -o ./json

## 出力サンプル

### テキスト出力

```
[[記事タイトル]]

記事の内容がセクションと段落で表示されます...

CATEGORIES: カテゴリ1, カテゴリ2, カテゴリ3
```

### JSON/JSONL出力

各行に1つのJSONオブジェクト：

```json
{"title": "記事タイトル", "page_id": 12345, "revision_id": 67890, "categories": ["カテゴリ1", "カテゴリ2"], "text": "...", "redirect": null}
```

`page_id` と `revision_id` はダンプに記録されたページと版の `<id>` です。各レコードが
どの記事のどの版から取り出されたかを後から辿れます。
そのダンプのメタデータ索引にページ属性を取り込んである場合（`--import-page-props`、
[docs/INDEXES.md](docs/INDEXES.md) 参照）、その後に `qid`・`sort_key`・`disambiguation` の3項目が常に続きます。
QID・並べ替えの鍵がなければ `null`、曖昧さ回避の印がなければ `false`。未取り込みなら3項目とも出しません。

`disambiguation` は MediaWiki 自身の印で、題名の形だけでは拾えない曖昧さ回避ページも識別できます。
`sort_key` の意味は言語版ごとに異なります。日本語版では通常、濁点・半濁点を落とし、小書きの仮名を
大書きにした並べ替え用の読み（例: 言語→「けんこ」）、英語版では「姓, 名」の形などです。
読みそのものではありませんが、読みの候補の照合に使えます。WP2TXT は値を解釈せず、そのまま渡します。

`--lead-terms` を付けると、記事の導入部で示される語の一覧も出力します：

```json
"lead_terms": [
  {"index": 0, "text": "東京", "notes": ["とうきょう", "Tokyo"], "notes_text": "とうきょう、Tokyo",
   "source": "bold", "span": {"bold": [0, 8], "paren": [8, 21]}}
]
```

- `source: "bold"` — 導入部で太字を含む最初の段落の太字（最大5個）と、その直後の括弧の中身。
  括弧の中身は最上位の読点・カンマ・セミコロンで区切って `notes` に入れる（`notes_text` は区切る前）。
  テンプレート・画像の説明文・脚注、`nowiki`・`pre` などの字義どおりの領域、および
  `gallery`・`timeline` の太字は対象外。`code` は通常の書式タグなので、中の太字も対象
- `source: <テンプレート名>` — `{{読み仮名}}` などの読みのテンプレート。`text` と `reading` の組
- `span` はダンプに記録された記事の wikitext（XML の実体参照を戻しただけのもの）での文字位置
  `[開始, 終了)`。各語の根拠をあとから切り出して確かめられる
- 解釈はしない。括弧の中のどれが読みで、どれが原語や日付かの判断は利用側に任せる

`--lead-terms` と `--ractor` は併用できません。実験的な Ractor 経路の JSON には
ページ ID・リビジョン ID が含まれないため、選択時に警告します。取り込み済みの属性3項目は、
この経路でも親プロセス側で付与します。

リダイレクト記事の場合：

```json
{"title": "NYC", "page_id": 23456, "revision_id": 78901, "categories": [], "text": "", "redirect": "New York City"}
```

## キャッシュ管理

    $ wp2txt --cache-status           # キャッシュ状態を表示
    $ wp2txt --cache-clear            # 全キャッシュをクリア
    $ wp2txt --cache-clear --lang=ja  # 日本語のみクリア
    $ wp2txt --update-cache           # 新しいダンプの版を今すぐ確認

wp2txtはWikimediaが完了としている最新のダンプを使います。新しい版の確認は `dump_expiry_days`（デフォルト: 30日）に1回までで、`--update-cache` を付けるとすぐに確認します。`--dump-date YYYYMMDD` で版を指定することもできます：

    $ wp2txt --lang=ja --dump-date=20261101 --articles="東京" -o ./articles

キャッシュしたファイルは、Wikimediaがその版について公開しているサイズとSHA-1ダイジェストで照合します。一致しないファイルは `<name>.bad-<time>` として退避し、取得し直します。ネットワークにつながらないときは、キャッシュにある最新の版を使います。版ごとのファイルはハードリンクで専用のディレクトリに置くため、キャッシュディレクトリはハードリンクを作れるファイルシステム上に置いてください。

## 詳細オプション

### コンテンツタイプマーカー

特殊コンテンツはデフォルトでマーカープレースホルダーに置き換えられます：

**インラインマーカー**（文中に出現）：

| マーカー | コンテンツタイプ |
|----------|------------------|
| `[MATH]` | 数式 |
| `[CODE]` | インラインコード |
| `[CHEM]` | 化学式 |
| `[IPA]` | IPA発音記号 |

**ブロックマーカー**（独立したコンテンツ）：

| マーカー | コンテンツタイプ |
|----------|------------------|
| `[CODEBLOCK]` | ソースコードブロック |
| `[TABLE]` | Wikiテーブル |
| `[INFOBOX]` | 情報ボックス |
| `[NAVBOX]` | ナビゲーションボックス |
| `[GALLERY]` | 画像ギャラリー |
| `[REFERENCES]` | 参考文献リスト |
| `[SCORE]` | 楽譜 |
| `[TIMELINE]` | タイムライングラフィック |
| `[GRAPH]` | グラフ/チャート |
| `[SIDEBAR]` | サイドバーテンプレート |
| `[MAPFRAME]` | インタラクティブ地図 |
| `[IMAGEMAP]` | クリッカブル画像マップ |

`--markers`で設定：

    $ wp2txt --lang=ja --markers=all -o ./text        # 全マーカー（デフォルト）
    $ wp2txt --lang=ja --markers=math,code -o ./text  # MATHとCODEのみ

**注意**: `--markers=none`は非推奨です。特殊コンテンツの完全な削除は周囲のテキストを意味不明にする可能性があります。

### テンプレート展開

テンプレートはデフォルトで展開します。日本語、英語、ドイツ語、フランス語、スペイン語、イタリア語、ロシア語、中国語、ポルトガル語、オランダ語、ポーランド語、アラビア語、韓国語の各版では、よく使われるインラインのテンプレートを、その版の表示から学んだパターンでその版と同じように表示します。たとえば `{{lang-de|Wort}}` は日本語版では「ドイツ語: Wort」、英語版では「German: Wort」になります。出力を計算するテンプレート（単位換算、年齢、座標）は再現せず、記事に書かれた値を残します。年齢はダンプの日付から数えます。wp2txtが知らないテンプレートは、最初の名前なし引数に置き換えます（その引数が言語コードで後に別の引数があれば、そちらを使います）。

その他の一般的なテンプレートはwp2txt独自の規則で展開します：

| テンプレート | 出力 |
|--------------|------|
| `{{birth date\|1990\|5\|15}}` | May 15, 1990 |
| `{{convert\|100\|km\|mi}}` | 100 km |
| `{{coord\|35\|41\|N\|139\|41\|E}}` | 35°41′N 139°41′E |
| `{{lang\|ja\|日本語}}` | 日本語 |
| `{{nihongo\|Tokyo\|東京\|Tōkyō}}` | Tokyo (東京, Tōkyō) |
| `{{frac\|1\|2}}` | 1/2 |
| `{{circa\|1900}}` | c. 1900 |

サポート対象：日付/年齢テンプレート、単位変換、座標、言語タグ、引用、分数など。パーサー関数（`{{#if:}}`、`{{#switch:}}`）とマジックワード（`{{PAGENAME}}`、`{{CURRENTYEAR}}`）もサポート。

`--no-expand-templates`で無効化。

### 引用抽出

デフォルトでは引用テンプレートは削除されます。`--extract-citations`でフォーマットされた引用を抽出：

    $ wp2txt --lang=ja --extract-citations -o ./text

サポート対象：`{{cite book}}`、`{{cite web}}`、`{{cite news}}`、`{{cite journal}}`、`{{Citation}}`など。

## コマンドラインオプション

    Usage: wp2txt [options]

    入力ソース（--input または --lang のいずれかが必須）:
      -i, --input=<s>                  圧縮ファイル(bz2)またはXMLファイルへのパス
      -L, --lang=<s>                   Wikipedia言語コード（例: ja, en, de）
      -A, --articles=<s>               特定の記事タイトル（カンマ区切り）
      --articles-file=<s>              記事タイトルのファイル（1行に1つ）
      -w, --no-follow-redirects        リダイレクトのページそのものを抽出
      -G, --from-category=<s>          Wikipediaカテゴリから記事を抽出
      -D, --depth=<i>                  サブカテゴリ再帰深度（デフォルト: 0）
      -y, --yes                        確認プロンプトをスキップ
      --dry-run                        カテゴリ抽出をプレビュー
      --allow-incomplete-category      カテゴリを最後まで一覧できないとき、取得できた分を抽出
      -U, --update-cache               新しいダンプの版を今すぐ確認
      --dump-date=<s>                  この日付（YYYYMMDD）のダンプを使う

    出力オプション:
      -o, --output-dir=<s>             出力ディレクトリ（デフォルト: カレント）
      -j, --format=<s>                 出力形式: text または json（デフォルト: text）
      -f, --file-size=<i>              出力ファイルサイズ（MB）（デフォルト: 10, 0=単一）

    キャッシュ管理:
      --cache-dir=<s>                  キャッシュディレクトリ（デフォルト: ~/.wp2txt/cache）
      --cache-status                   キャッシュ状態を表示して終了
      --cache-clear                    キャッシュをクリアして終了

    設定:
      --config-init                    デフォルト設定を作成（~/.wp2txt/config.yml）
      --config-path=<s>                設定ファイルへのパス

    抽出モード（排他的）:
      -g, --category-only              タイトルとカテゴリのみ抽出
      -s, --summary-only               タイトル、カテゴリ、サマリーを抽出
      -M, --metadata-only              タイトル、見出し、カテゴリのみ抽出

    セクション抽出:
      -S, --sections=<s>               特定セクションを抽出（カンマ区切り、大文字小文字区別なし）
      --section-output=<s>             出力モード: structured または combined（デフォルト: structured）
      --min-section-length=<i>         最小セクション長（文字数）（デフォルト: 0）
      --skip-empty                     該当セクションのない記事をスキップ
      --alias-file=<s>                 セクション別名定義ファイル（YAML形式）
      --no-section-aliases             セクション別名マッチングを無効化（完全一致のみ）
      --section-stats                  セクション見出しの統計を収集・出力（JSON）
      --show-matched-sections          JSON出力にmatched_sectionsフィールドを含める

    コンテンツフィルタリング:
      -a, --category, --no-category    カテゴリ情報を表示（デフォルト: true）
      -t, --title, --no-title          ページタイトルを保持（デフォルト: true）
      -d, --heading, --no-heading      セクションタイトルを保持（デフォルト: true）
      -l, --list                       リスト項目を保持（デフォルト: false）
      --table                          Wikiテーブルの内容を保持（デフォルト: false）
      -p, --pre                        整形済みテキストブロックを保持（デフォルト: false）
      -r, --ref                        参照を[ref]...[/ref]形式で保持（デフォルト: false）
      --multiline                      複数行テンプレートを保持（デフォルト: false）
      -e, --redirect                   リダイレクト先を表示（デフォルト: false）
      -m, --marker, --no-marker        リストマーカーを表示（デフォルト: true）
      -k, --markers=<s>                コンテンツマーカー（デフォルト: all）
      -C, --extract-citations          フォーマットされた引用を抽出
      -E, --expand-templates           テンプレートを展開（デフォルト: true）
          --no-expand-templates        テンプレート展開を無効化

    パフォーマンス:
      -n, --num-procs=<i>              並列プロセス数（デフォルト: 自動）
      --no-turbo                       ターボモードを無効化（ディスク容量節約、低速）
      -R, --ractor                     Ractor並列処理を使用（Ruby 4.0+、ストリーミングのみ）
      -b, --bz2-gem                    システムコマンドの代わりにbzip2-ruby gemを使用

    出力制御:
      -q, --quiet                      進捗出力を抑制（エラーのみ表示）
      --no-color                       カラー出力を無効化

    情報:
      -v, --version                    バージョンを表示
      -h, --help                       ヘルプを表示

## 設定ファイル

永続的な設定を作成：

    $ wp2txt --config-init

`~/.wp2txt/config.yml`が作成されます：

```yaml
cache:
  dump_expiry_days: 30      # 新しいダンプの版を確認する間隔の日数（1-365）
  directory: ~/.wp2txt/cache

defaults:
  format: text              # デフォルト出力形式
  depth: 0                  # デフォルトサブカテゴリ深度
```

コマンドラインオプションは設定ファイルの設定を上書きします。

## オフライン索引・クエリ・MCPサーバー

テキスト抽出に加えて、wp2txtはダンプを**ローカルな版固定データベース**に変換できます。
カテゴリ・節見出し・リダイレクト・（オプションで）記事全文のSQLite索引、言語版横断比較のための
言語間リンク（langlinks）— すべてオフラインで悉皆的にクエリでき、MCPサーバー経由で
LLMエージェントにも公開できます。

```console
$ wp2txt --build-index --fulltext --lang=ja      # 索引の構築
$ wp2txt --find-articles --in-category "映画作品" -D 3 --has-section "あらすじ" --lang=ja
$ wp2txt --search "タイムループ" --in-category "映画作品" -D 3 --lang=ja
$ wp2txt --import-langlinks -L ja --langlinks-langs en,de,fr,zh,ko
$ wp2txt-mcp --lang=ja                           # LLMエージェント向けMCPサーバー
```

これらのクエリは全記事を走査します（`0件` は当該ダンプ版にその語が存在しないことを
意味します）。抽出結果には dump 版とクエリを記録した `.meta.json` サイドカーが付き、
あとから再現できます。

**→ 詳細は [docs/INDEXES.md](docs/INDEXES.md)（英語）を参照**：
索引構築、オフラインクエリ、全文検索、言語間リンク、言語版横断SQL、MCPツール一覧。

## パフォーマンス

MacBook Air M4でのベンチマーク結果（7並列プロセス、ターボモード、ダウンロード時間除く）:

| Wikipedia | ダンプサイズ | 記事数 | 処理時間 | 出力 |
|-----------|-------------|--------|----------|------|
| 日本語    | 4.37 GB     | 1,485,937 | 約27分 | 463ファイル (4.5 GB) |
| 英語      | 24.2 GB     | 約680万   | 約2時間 | 2,000ファイル (20 GB) |

ターボモード（デフォルト）はbz2をXMLチャンクに分割してから並列処理します。ディスク容量を節約するには`--no-turbo`を使用してください（処理速度は低下します）。

## 注意事項

* 特殊コンテンツ（数式、コードなど）はデフォルトでプレースホルダーでマークされます。
* マークアップのバリエーションや言語固有のフォーマットにより、一部のテキストが正しく抽出されない場合があります。

## 変更履歴

詳細なリリースノートは[CHANGELOG.md](CHANGELOG.md)を参照してください。

**v2.5.0（2026年11月）**: 記事指定の抽出でダンプの必要な部分だけを取得し、指定した全タイトルの結果を報告（マニフェスト、終了コード）、ダンプの版の検証、カテゴリ一覧の完全な取得、各言語版の表示どおりのテンプレート展開。

**v2.4.0（2026年10月）**: JSON出力の導入語（lead terms）、被リンク数、page_propsからのWikidata IDと曖昧さ回避の印、日本語の読み仮名と仮リンクの保持。

**v2.3.0（2026年7月）**: 言語間リンク取り込み、言語版横断SQL（multi-dump ATTACH）、明示タイトル集合の抽出、SQL結果のファイル出力と再現性サイドカー、GHCRイメージ公開。

**v2.2.0（2026年7月）**: オフラインメタデータ索引、FTS5全文検索、MCPサーバー、query_sql、抽出ジョブ。

**v2.1.0（2026年2月）**: SQLiteキャッシュ、Ractor並列処理（Ruby 4.0+）、テンプレート展開、コンテンツマーカー、Dockerイメージ更新。

**v2.0.0（2026年1月）**: 自動ダウンロードモード、カテゴリベース抽出、タイトル指定抽出、JSON出力、ストリーミング処理、Ruby 4.0サポート。

## 便利なリンク

* [Wikipedia Database backup dumps](http://dumps.wikimedia.org/backup-index.html)

## 著者

* 長谷部陽一郎 (<yohasebe@gmail.com>)

## 参考文献

研究で以下のいずれかを言及していただけると幸いです。

* Yoichiro HASEBE. 2006. [Method for using Wikipedia as Japanese corpus.](http://ci.nii.ac.jp/naid/110006226727) _Doshisha Studies in Language and Culture_ 9(2), 373-403.
* 長谷部陽一郎. 2006. [Wikipedia日本語版をコーパスとして用いた言語研究の手法](http://ci.nii.ac.jp/naid/110006226727). 『言語文化』9(2), 373-403.

BibTeX:

```
@misc{wp2txt_2026,
  author = {Yoichiro Hasebe},
  title = {WP2TXT: A command-line toolkit to extract text content and category data from Wikipedia dump files},
  url = {https://github.com/yohasebe/wp2txt},
  year = {2026}
}
```

## ライセンス

このソフトウェアはMITライセンスの下で配布されています。LICENSEファイルを参照してください。
