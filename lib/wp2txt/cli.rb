# frozen_string_literal: true

require "optimist"
require_relative "version"
require_relative "multistream"
require_relative "config"
require_relative "memory_monitor"

module Wp2txt
  # CLI option parsing and validation
  module CLI
    class << self
      # Get the optimal number of processors for this system
      # Based on CPU cores and available memory
      # @return [Integer] Optimal number of parallel processes
      def max_processors
        MemoryMonitor.optimal_processes
      end

      # Load configuration
      # @return [Config] Configuration object
      def load_config(config_path = nil)
        path = config_path || Config.default_path
        @config = Config.load(path)
      end

      # Get current config (lazy load)
      # @return [Config] Configuration object
      def config
        @config ||= load_config
      end

      # Parse command line options
      # @param args [Array<String>] Command line arguments
      # @return [Hash] Parsed options
      def parse_options(args)
        # Pre-load config for defaults
        cfg = config

        opts = Optimist.options(args) do
          version Wp2txt::VERSION
          banner <<~BANNER
            WP2TXT extracts plain text data from Wikipedia dump files.

            Usage:
              wp2txt --lang=ja [options]                    # Auto-download and process
              wp2txt --input=FILE [options]                 # Process local file
              wp2txt --lang=en --from-category="Cities" -o ./output  # Extract category
              wp2txt --lang=en --from-category="Cities" --dry-run    # Preview only
              wp2txt --cache-status                         # Show cache status
              wp2txt --cache-clear [--lang=CODE]            # Clear cache
              wp2txt --config-init                          # Create default config file

            Options:
          BANNER

          # Input source (one of --input or --lang required, unless cache operations)
          opt :input, "Path to compressed file (bz2) or XML file",
              type: String, short: "-i"
          opt :lang, "Wikipedia language code (e.g., ja, en, de) for auto-download",
              type: String, short: "-L"
          opt :articles, "Specific article titles to extract (comma-separated, requires --lang)",
              type: String, short: "-A"
          opt :articles_file, "File of article titles to extract, one per line (requires --lang)",
              type: String
          opt :no_follow_redirects, "Extract redirect pages themselves instead of the articles they point to",
              default: false
          opt :from_category, "Extract articles from Wikipedia category (requires --lang)",
              type: String, short: "-G"
          opt :depth, "Subcategory recursion depth for --from-category (0 = no recursion)",
              default: cfg.default_depth, type: Integer, short: "-D"
          opt :yes, "Skip confirmation prompt for category extraction",
              default: false, short: "-y"
          opt :dry_run, "Preview category extraction without downloading",
              default: false
          opt :allow_incomplete_category, "Extract what was listed when a category cannot be listed in full",
              default: false
          opt :update_cache, "Check for the newest dump version now instead of using the one checked recently",
              default: false, short: "-U"
          opt :dump_date, "Use the dump of this date (YYYYMMDD) instead of the newest (requires --lang)",
              type: :string

          # Output options
          opt :output_dir, "Path to output directory",
              default: Dir.pwd, type: String, short: "-o"
          opt :format, "Output format: text or json (JSONL)",
              default: cfg.default_format, short: "-j"

          # Cache management
          opt :cache_dir, "Cache directory for downloaded dumps",
              default: cfg.cache_directory, type: String
          opt :cache_status, "Show cache status and exit",
              default: false
          opt :cache_clear, "Clear cache and exit",
              default: false
          opt :config_init, "Create default configuration file (~/.wp2txt/config.yml)",
              default: false
          opt :config_path, "Path to configuration file",
              type: String

          # Processing options
          opt :category, "Show article category information",
              default: true, short: "-a"
          opt :category_only, "Extract only article title and categories",
              default: false, short: "-g"
          opt :summary_only, "Extract only title, categories, and summary",
              default: false, short: "-s"
          opt :metadata_only, "Extract only title, section headings, and categories (for analysis)",
              default: false, short: "-M"

          # Section extraction options
          opt :sections, "Extract specific sections (comma-separated, 'summary' for lead text)",
              type: String, short: "-S"
          opt :section_output, "Section output mode: 'structured' (default) or 'combined'",
              default: "structured"
          opt :min_section_length, "Minimum section length in characters (shorter sections become null)",
              default: 0, type: Integer
          opt :skip_empty, "Skip articles with no matching sections",
              default: false
          opt :alias_file, "Custom section alias definitions file (YAML format)",
              type: String
          opt :no_section_aliases, "Disable section alias matching (exact match only)",
              default: false
          opt :section_stats, "Collect and output section heading statistics (JSON)",
              default: false
          opt :show_matched_sections, "Include matched_sections field in JSON output (shows actual headings)",
              default: false

          # Metadata index options (offline exhaustive queries)
          opt :build_index, "Build local metadata index (categories, sections) from a multistream dump",
              default: false, short: :none
          opt :find_articles, "List article titles matching index filters (requires built index)",
              default: false, short: :none
          opt :in_category, "Filter by category for --find-articles (recursion depth via --depth)",
              type: String, short: :none
          opt :has_section, "Filter by section heading for --find-articles (alias-aware)",
              type: String, short: :none
          opt :title_match, "Filter by title substring for --find-articles",
              type: String, short: :none
          opt :limit, "Maximum number of titles to output with --find-articles (0 = no limit)",
              default: 0, type: Integer, short: :none
          opt :fulltext, "Also build the full-text (FTS5) index with --build-index",
              default: false, short: :none
          opt :fts_tokenizer, "FTS tokenizer: unicode61, trigram, or porter (default: auto by language)",
              type: String, short: :none
          opt :search, "Full-text search query (requires --build-index --fulltext beforehand)",
              type: String, short: :none
          opt :skip_fts_optimize, "Skip the final optimize step of the full-text build (much faster build; queries slightly slower until --fts-optimize is run)",
              default: false, short: :none
          opt :fts_optimize, "Optimize an existing full-text index (merge segments; idempotent)",
              default: false, short: :none

          # Langlinks import (interlanguage links into the metadata index)
          opt :import_langlinks, "Import interlanguage links (langlinks dump) into the metadata index (requires --lang)",
              default: false, short: :none
          opt :langlinks_file, "Use a local langlinks .sql(.gz) file instead of downloading (with --import-langlinks)",
              type: String, short: :none
          opt :langlinks_langs, "Comma-separated target languages to import with --import-langlinks (default: all)",
              type: String, short: :none

          # Wikidata item IDs and incoming-link counts, added to an existing metadata index
          opt :import_page_props, "Import Wikidata IDs, disambiguation flags, and sort keys (page_props dump) into the metadata index (requires --lang)",
              default: false, short: :none
          opt :page_props_file, "Use a local page_props .sql(.gz) file instead of downloading (with --import-page-props)",
              type: String, short: :none
          opt :count_links, "Count incoming links to each article and store them in the metadata index (requires --lang)",
              default: false, short: :none
          opt :lead_terms, "Add the lead's bold terms, their parenthesized notes, and reading templates to JSON output",
              default: false, short: :none

          opt :file_size, "Approximate size (in MB) of each output file (0 for single file)",
              default: 10, short: "-f"
          opt :num_procs, "Number of parallel processes (auto-detected based on CPU/memory)",
              type: Integer, short: "-n"
          opt :title, "Keep page titles in output",
              default: true, short: "-t"
          opt :heading, "Keep section titles in output",
              default: true, short: "-d"
          opt :list, "Keep unprocessed list items in output",
              default: false, short: "-l"
          opt :table, "Keep wiki table content in output",
              default: false
          opt :pre, "Keep preformatted text blocks in output",
              default: false, short: "-p"
          opt :ref, "Keep reference notations [ref]...[/ref]",
              default: false, short: "-r"
          opt :multiline, "Keep multi-line templates in output",
              default: false
          opt :redirect, "Show redirect destination",
              default: false, short: "-e"
          opt :marker, "Show symbols prefixed to list items",
              default: true, short: "-m"
          opt :markers, "Content type markers (math,code,chem,table,score,timeline,graph,ipa or 'all')",
              default: "all", short: "-k"
          opt :extract_citations, "Extract formatted citations instead of removing them",
              default: false, short: "-C"
          opt :expand_templates, "Expand common templates (birth date, convert, etc.) to readable text",
              default: true, short: "-E"
          opt :bz2_gem, "Use Ruby's bzip2-ruby gem instead of system command",
              default: false, short: "-b"
          opt :ractor, "Use Ractor for parallel processing (Ruby 4.0+, streaming mode only)",
              default: false, short: "-R"
          opt :no_turbo, "Disable turbo mode (use streaming instead, saves disk space)",
              default: false

          # Output control
          opt :quiet, "Suppress progress output (only show errors and final result)",
              default: false, short: "-q"
          opt :no_color, "Disable colored output (also respects NO_COLOR env variable)",
              default: false

          # Deprecated options
          opt :convert, "[DEPRECATED] No longer needed",
              default: true, short: "-c"
          opt :del_interfile, "[DEPRECATED] Intermediate files no longer created",
              default: false, short: "-x"
        end

        validate_options!(opts)
        opts
      end

      # Validate parsed options
      def validate_options!(opts)
        # Cache and config operations don't need input/lang
        return if opts[:cache_status] || opts[:cache_clear] || opts[:config_init]

        # Either --input or --lang is required
        if opts[:input].nil? && opts[:lang].nil?
          Optimist.die "Either --input or --lang is required"
        end

        # Cannot specify both --input and --lang
        if opts[:input] && opts[:lang]
          Optimist.die "Cannot specify both --input and --lang"
        end

        # --depth must be >= 0
        if opts[:depth] < 0
          Optimist.die :depth, "must be 0 or greater"
        end

        # Warn if depth > 3 (can result in many articles)
        if opts[:depth] > 3
          warn "Warning: --depth > 3 may result in a very large number of articles"
        end

        validate_targeted_extraction!(opts)

        # --dry-run only makes sense with --from-category
        if opts[:dry_run] && opts[:from_category].nil?
          Optimist.die "--dry-run requires --from-category"
        end

        # --yes only makes sense with --from-category
        if opts[:yes] && opts[:from_category].nil?
          Optimist.die "--yes requires --from-category"
        end

        # Validate --input exists
        if opts[:input] && !File.exist?(opts[:input])
          Optimist.die :input, "file does not exist"
        end

        if opts[:dump_date]
          Optimist.die :dump_date, "must be a date as YYYYMMDD" unless opts[:dump_date].match?(/\A\d{8}\z/)
          Optimist.die "--dump-date requires --lang" unless opts[:lang]
        end

        # Validate language code
        if opts[:lang] && !valid_language_code?(opts[:lang])
          Optimist.die :lang, "invalid language code format"
        end

        # Validate output directory exists
        unless File.exist?(opts[:output_dir])
          Optimist.die :output_dir, "directory does not exist"
        end

        # Validate format
        unless %w[text json].include?(opts[:format].to_s.downcase)
          Optimist.die :format, "must be 'text' or 'json'"
        end

        # Validate file_size
        Optimist.die :file_size, "must be 0 or larger" if opts[:file_size] < 0

        # Validate --alias-file exists and is valid YAML
        if opts[:alias_file]
          unless File.exist?(opts[:alias_file])
            Optimist.die :alias_file, "file does not exist"
          end
          begin
            require "yaml"
            YAML.safe_load(File.read(opts[:alias_file]), permitted_classes: [Symbol])
          rescue Psych::SyntaxError => e
            Optimist.die :alias_file, "invalid YAML syntax: #{e.message}"
          end
        end

        # Extraction modes are mutually exclusive
        extraction_modes = []
        extraction_modes << "--category-only" if opts[:category_only]
        extraction_modes << "--summary-only" if opts[:summary_only]
        extraction_modes << "--metadata-only" if opts[:metadata_only]
        if extraction_modes.size > 1
          Optimist.die "#{extraction_modes.join(', ')} cannot be combined (choose one extraction mode)"
        end

        # --sections conflicts with extraction modes
        if opts[:sections] && extraction_modes.any?
          Optimist.die "--sections cannot be used with #{extraction_modes.first}"
        end

        # --section-stats is a standalone mode
        if opts[:section_stats]
          if opts[:sections]
            Optimist.die "--section-stats cannot be used with --sections"
          end
          if extraction_modes.any?
            Optimist.die "--section-stats cannot be used with #{extraction_modes.first}"
          end
        end

        # --show-matched-sections only works with JSON format
        if opts[:show_matched_sections] && opts[:format].to_s.downcase != "json"
          Optimist.die "--show-matched-sections requires --format json"
        end

        # Metadata index options
        if opts[:build_index] && opts[:find_articles]
          Optimist.die "--build-index and --find-articles cannot be combined (build first, then query)"
        end

        %i[in_category has_section title_match].each do |key|
          if opts[key] && !opts[:find_articles] && !opts[:search]
            Optimist.die "--#{key.to_s.tr('_', '-')} requires --find-articles or --search"
          end
        end

        Optimist.die :limit, "must be 0 or greater" if opts[:limit].negative?

        if opts[:fulltext] && !opts[:build_index]
          Optimist.die "--fulltext requires --build-index"
        end

        if opts[:fts_tokenizer] && !%w[unicode61 trigram porter].include?(opts[:fts_tokenizer])
          Optimist.die :fts_tokenizer, "must be unicode61, trigram, or porter"
        end

        if opts[:skip_fts_optimize] && !opts[:fulltext]
          Optimist.die "--skip-fts-optimize requires --build-index --fulltext"
        end

        if opts[:fts_optimize] && (opts[:build_index] || opts[:find_articles] || opts[:search])
          Optimist.die "--fts-optimize is a standalone mode (cannot combine with --build-index/--find-articles/--search)"
        end

        if opts[:search] && (opts[:build_index] || opts[:find_articles])
          Optimist.die "--search cannot be combined with --build-index/--find-articles"
        end

        # Langlinks import is a standalone mode requiring --lang
        if opts[:import_langlinks]
          Optimist.die "--import-langlinks requires --lang" if opts[:lang].nil?

          conflicts = []
          conflicts << "--build-index" if opts[:build_index]
          conflicts << "--find-articles" if opts[:find_articles]
          conflicts << "--search" if opts[:search]
          conflicts << "--fts-optimize" if opts[:fts_optimize]
          conflicts << "--articles" if opts[:articles]
          conflicts << "--from-category" if opts[:from_category]
          conflicts << "--section-stats" if opts[:section_stats]
          unless conflicts.empty?
            Optimist.die "--import-langlinks cannot be combined with #{conflicts.join(', ')}"
          end
        end

        # Page-props import and link counting are standalone modes on an existing index
        { import_page_props: "--import-page-props", count_links: "--count-links" }.each do |key, flag|
          next unless opts[key]

          Optimist.die "#{flag} requires --lang" if opts[:lang].nil?
          others = { build_index: "--build-index", find_articles: "--find-articles", search: "--search",
                     fts_optimize: "--fts-optimize", import_langlinks: "--import-langlinks",
                     import_page_props: "--import-page-props", count_links: "--count-links",
                     articles: "--articles", from_category: "--from-category", section_stats: "--section-stats" }
          conflicts = others.reject { |k, _| k == key }.select { |k, _| opts[k] }.values
          Optimist.die "#{flag} cannot be combined with #{conflicts.join(', ')}" unless conflicts.empty?
        end

        if opts[:page_props_file] && !opts[:import_page_props]
          Optimist.die "--page-props-file requires --import-page-props"
        end

        if opts[:page_props_file] && !File.exist?(opts[:page_props_file])
          Optimist.die :page_props_file, "file does not exist"
        end

        if opts[:lead_terms] && opts[:format].to_s != "json"
          Optimist.die "--lead-terms requires --format json"
        end

        if opts[:lead_terms] && opts[:ractor]
          Optimist.die "--lead-terms cannot be combined with --ractor"
        end
        if opts[:ractor] && opts[:format].to_s == "json"
          warn "Warning: --ractor JSON output does not include page IDs or revision IDs"
        end

        if opts[:langlinks_file] && !opts[:import_langlinks]
          Optimist.die "--langlinks-file requires --import-langlinks"
        end

        if opts[:langlinks_file] && !File.exist?(opts[:langlinks_file])
          Optimist.die :langlinks_file, "file does not exist"
        end

        if opts[:langlinks_langs] && !opts[:import_langlinks]
          Optimist.die "--langlinks-langs requires --import-langlinks"
        end

        if opts[:langlinks_langs]
          invalid = opts[:langlinks_langs].split(",").map(&:strip).reject(&:empty?) -
                    opts[:langlinks_langs].split(",").map(&:strip).grep(/\A[a-z][a-z0-9-]{1,11}\z/)
          Optimist.die :langlinks_langs, "invalid language code(s): #{invalid.join(', ')}" unless invalid.empty?
        end

        if opts[:build_index] || opts[:find_articles] || opts[:search] || opts[:fts_optimize]
          conflicts = []
          conflicts << "--articles" if opts[:articles]
          conflicts << "--from-category" if opts[:from_category]
          conflicts << "--section-stats" if opts[:section_stats]
          unless conflicts.empty?
            Optimist.die "--build-index/--find-articles/--search cannot be combined with #{conflicts.join(', ')}"
          end
        end
      end

      # Parse article list from comma-separated string
      def parse_article_list(articles_str)
        return [] if articles_str.nil? || articles_str.empty?
        articles_str.split(",").map(&:strip).reject(&:empty?)
      end

      # Options of the targeted extraction modes (--articles, --articles-file,
      # --from-category): which need one of them, and which cannot go with them
      TARGETED_MODES = %i[articles articles_file from_category].freeze
      TARGETED_OPTIONS = %i[no_follow_redirects].freeze
      CATEGORY_OPTIONS = %i[allow_incomplete_category].freeze
      WHOLE_DUMP_OPTIONS = %i[section_stats ractor no_turbo build_index find_articles search fts_optimize
                              import_langlinks import_page_props count_links].freeze

      def validate_targeted_extraction!(opts)
        flag = ->(key) { "--#{key.to_s.tr('_', '-')}" }
        modes = TARGETED_MODES.select { |key| opts[key] }
        Optimist.die "#{modes.map(&flag).join(', ')} cannot be combined" if modes.size > 1
        modes.each do |key|
          Optimist.die "#{flag.(key)} requires --lang" unless opts[:lang]
          Optimist.die "#{flag.(key)} cannot be used with --input" if opts[:input]
        end
        if opts[:articles_file] && !File.file?(opts[:articles_file])
          Optimist.die :articles_file, "file does not exist"
        end
        TARGETED_OPTIONS.each do |key|
          Optimist.die "#{flag.(key)} requires #{TARGETED_MODES.map(&flag).join(', ')}" if opts[key] && modes.empty?
        end
        CATEGORY_OPTIONS.each do |key|
          Optimist.die "#{flag.(key)} requires --from-category" if opts[key] && !opts[:from_category]
        end
        return if modes.empty?

        WHOLE_DUMP_OPTIONS.each do |key|
          Optimist.die "#{flag.(key)} cannot be used with #{flag.(modes.first)}" if opts[key]
        end
      end

      # Check if a language code is valid
      # Valid codes: 2-10 lowercase letters (e.g., en, ja, simple, zh-yue)
      def valid_language_code?(code)
        return false if code.nil? || code.empty?
        # Allow codes like: en, ja, zh, simple, zh-yue, etc.
        code.match?(/\A[a-z]{2,10}(-[a-z]{2,10})?\z/)
      end

      # Get default cache directory
      def default_cache_dir
        Config::DEFAULT_CACHE_DIR
      end
    end
  end
end
