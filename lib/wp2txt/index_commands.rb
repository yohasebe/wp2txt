# frozen_string_literal: true

require "json"
require_relative "metadata_index"
require_relative "fts_index"
require_relative "langlinks_importer"
require_relative "page_props_importer"
require_relative "link_counter"
require_relative "corpus"
require_relative "multistream"
require_relative "memory_monitor"

module Wp2txt
  # CLI command handlers for --build-index and --find-articles.
  # Mixed into WpApp (bin/wp2txt); relies on CliUI helpers for output.
  module IndexCommands
    # Build (or refresh) the local metadata index for a dump
    def run_build_index(opts)
      multistream_path, index_path = resolve_dump_paths(opts, download: true)
      return CliUI::EXIT_ERROR unless multistream_path

      db_path = MetadataIndex.path_for(multistream_path, cache_dir: opts[:cache_dir])
      meta = MetadataIndex.new(db_path)

      if meta.valid_for?(multistream_path) && !opts[:update_cache]
        print_success("Metadata index is up to date: #{db_path}")
        print_index_stats(meta.stats)
        meta.close
        return CliUI::EXIT_SUCCESS unless opts[:fulltext]

        stream_offsets, = load_stream_offsets(index_path, opts)
        num_processes = opts[:num_procs] || MemoryMonitor.optimal_processes
        return build_fulltext_index(opts, multistream_path, stream_offsets, db_path, num_processes)
      end
      meta.close

      print_mode_banner("Build Metadata Index", {
        "Dump" => File.basename(multistream_path),
        "Output" => db_path
      })

      time_start = Time.now
      puts pastel.cyan("Loading multistream index...") unless quiet?
      stream_offsets, entry_count = load_stream_offsets(index_path, opts)
      if stream_offsets.empty?
        print_error("Multistream index is empty or unreadable: #{index_path}")
        return CliUI::EXIT_ERROR
      end

      num_processes = opts[:num_procs] || MemoryMonitor.optimal_processes
      puts pastel.cyan("Scanning #{entry_count} pages in #{stream_offsets.size} streams (#{num_processes} processes)...") unless quiet?

      ok = run_phase_isolated do
        builder = MetadataIndexBuilder.new(
          multistream_path, stream_offsets,
          db_path: db_path, num_processes: num_processes
        )

        last_report = Time.now
        built = builder.build do |done, total|
          now = Time.now
          if !quiet? && (now - last_report >= DEFAULT_PROGRESS_INTERVAL || done == total)
            last_report = now
            percent = (done.to_f / total * 100).round(1)
            elapsed = now - time_start
            eta = done.positive? ? (total - done) * (elapsed / done) : 0
            puts pastel.dim(format("  [%d/%d] %.1f%% | ETA: %s", done, total, percent, format_duration(eta)))
          end
        end

        puts unless quiet?
        print_success("Metadata index built in #{format_duration(Time.now - time_start)}")
        print_index_stats(built.stats)
        built.close
        true
      end
      return CliUI::EXIT_ERROR unless ok

      return build_fulltext_index(opts, multistream_path, stream_offsets, db_path, num_processes) if opts[:fulltext]

      CliUI::EXIT_SUCCESS
    end

    # Run a build phase in a forked child process. Each phase pumps its whole
    # dataset through the parent's heap (Marshal.load of every worker batch),
    # leaving a multi-GB high-water mark; a later phase forking workers from
    # that bloated parent duplicates it per worker via copy-on-write breakage
    # and OOMs the machine (observed on enwiki: 18GB per FTS worker). A child
    # process confines each phase's high-water mark to that phase.
    # @return [Boolean] whether the phase succeeded
    def run_phase_isolated(&block)
      return block.call unless Process.respond_to?(:fork)

      pid = Process.fork do
        status = 1
        begin
          status = block.call ? 0 : 1
        rescue StandardError => e
          warn "#{e.class}: #{e.message}"
        end
        $stdout.flush
        $stderr.flush
        exit!(status) # skip at_exit handlers; they belong to the parent
      end
      _, status = Process.waitpid2(pid)
      status.success?
    end

    # Load stream offsets without holding the full title index in memory.
    # The builders fork worker processes; a parent heap holding millions of
    # index entries (~14GB for enwiki) gets duplicated through copy-on-write
    # breakage in every child and OOMs the machine. Offsets are a small
    # integer array, so prefer reading just them from the SQLite cache.
    # @return [Array(Array<Integer>, Integer)] [stream_offsets, entry_count]
    def load_stream_offsets(index_path, opts)
      cache = IndexCache.new(index_path, cache_dir: opts[:cache_dir])
      if cache.valid?
        [cache.stream_offsets, cache.stats[:entry_count]]
      else
        # First run: parse the index (this also writes the SQLite cache),
        # then discard the entry hashes before any fork
        ms_index = MultistreamIndex.new(index_path, cache_dir: opts[:cache_dir], show_progress: !quiet?)
        offsets = ms_index.stream_offsets
        count = ms_index.size
        ms_index = nil
        GC.start
        GC.compact if GC.respond_to?(:compact)
        [offsets, count]
      end
    end

    # Build the FTS5 full-text index (Tier 2) after the metadata index
    def build_fulltext_index(opts, multistream_path, stream_offsets, meta_db_path, num_processes)
      fts_db_path = FtsIndex.path_for(multistream_path, cache_dir: opts[:cache_dir])
      tokenizer = opts[:fts_tokenizer] || FtsIndex.default_tokenizer(multistream_path)

      fts = FtsIndex.new(fts_db_path, meta_db_path)
      if fts.valid_for?(multistream_path) && !opts[:update_cache]
        print_success("Full-text index is up to date: #{fts_db_path}")
        fts.close
        return CliUI::EXIT_SUCCESS
      end
      fts.close

      puts pastel.cyan("Building full-text index (tokenizer: #{tokenizer})...") unless quiet?
      time_start = Time.now
      ok = run_phase_isolated do
        builder = FtsIndexBuilder.new(
          multistream_path, stream_offsets,
          db_path: fts_db_path, meta_db_path: meta_db_path,
          tokenizer: tokenizer, num_processes: num_processes,
          optimize: !opts[:skip_fts_optimize]
        )

        last_report = Time.now
        built = builder.build do |done, total|
          now = Time.now
          if !quiet? && (now - last_report >= DEFAULT_PROGRESS_INTERVAL || done == total)
            last_report = now
            percent = (done.to_f / total * 100).round(1)
            elapsed = now - time_start
            eta = done.positive? ? (total - done) * (elapsed / done) : 0
            puts pastel.dim(format("  [%d/%d] %.1f%% | ETA: %s", done, total, percent, format_duration(eta)))
          end
        end

        puts unless quiet?
        print_success("Full-text index built in #{format_duration(Time.now - time_start)}")
        stats = built.stats
        print_info("Tokenizer", stats[:tokenizer].to_s)
        print_info("Sections", stats[:section_count].to_s)
        print_info("Size", format_size(stats[:db_size]))
        unless stats[:optimized]
          print_info_message("Index is unoptimized (built with --skip-fts-optimize). Run 'wp2txt --fts-optimize' later for best query speed.")
        end
        built.close
        true
      end
      ok ? CliUI::EXIT_SUCCESS : CliUI::EXIT_ERROR
    end

    # Standalone optimize of an existing full-text index (--fts-optimize)
    def run_fts_optimize(opts)
      multistream_path, = resolve_dump_paths(opts, download: false)
      return CliUI::EXIT_ERROR unless multistream_path

      fts = FtsIndex.new(
        FtsIndex.path_for(multistream_path, cache_dir: opts[:cache_dir]),
        MetadataIndex.path_for(multistream_path, cache_dir: opts[:cache_dir])
      )
      unless fts.built?
        print_error("Full-text index not found for this dump.")
        print_info_message("Build it first with: wp2txt --build-index --fulltext #{opts[:lang] ? "-L #{opts[:lang]}" : "-i #{opts[:input]}"}")
        return CliUI::EXIT_ERROR
      end

      if fts.optimized?
        print_success("Full-text index is already optimized.")
        fts.close
        return CliUI::EXIT_SUCCESS
      end

      print_info_message("Optimizing full-text index (single-threaded; can take 30-60+ minutes on large indexes)...")
      time_start = Time.now
      fts.optimize!
      print_success("Optimize complete in #{format_duration(Time.now - time_start)}")
      print_info("Size", format_size(File.size(fts.db_path)))
      fts.close
      CliUI::EXIT_SUCCESS
    end

    # Full-text search from the CLI (--search)
    def run_search(opts)
      multistream_path, = resolve_dump_paths(opts, download: false)
      return CliUI::EXIT_ERROR unless multistream_path

      corpus = Corpus.new(
        multistream_path: multistream_path,
        index_path: resolve_dump_paths(opts, download: false)[1],
        cache_dir: opts[:cache_dir]
      )

      unless corpus.fts.built?
        print_error("Full-text index not found for this dump.")
        print_info_message("Build it first with: wp2txt --build-index --fulltext #{opts[:lang] ? "-L #{opts[:lang]}" : "-i #{opts[:input]}"}")
        return CliUI::EXIT_ERROR
      end

      result = corpus.search_text(
        opts[:search],
        sections: opts[:has_section] ? [opts[:has_section]] : nil,
        category: opts[:in_category],
        depth: opts[:in_category] ? opts[:depth] : 0,
        limit: opts[:limit].positive? ? opts[:limit] : 20,
        count: "exact"
      )

      if opts[:format].to_s.downcase == "json"
        puts JSON.generate(result)
      else
        result[:hits].each do |hit|
          puts "#{hit[:section_path]}: #{hit[:snippet]}"
        end
        $stderr.puts pastel.dim("# #{result[:returned]} of #{result[:total]} matches (dump: #{result[:dump]})")
      end
      corpus.close
      CliUI::EXIT_SUCCESS
    end

    # Import the official langlinks dump (interlanguage links) into the
    # metadata index. Version pinning: the langlinks file must carry the same
    # dump date as the built index (enforced by LanglinksImporter, no override)
    def run_import_langlinks(opts)
      manager = dump_manager(opts)
      multistream = manager.cached_multistream_path
      unless File.exist?(multistream)
        print_error("No cached dump found for '#{opts[:lang]}'.")
        print_info_message("Download and index it with: wp2txt --build-index -L #{opts[:lang]}")
        return CliUI::EXIT_ERROR
      end

      db_path = MetadataIndex.path_for(multistream, cache_dir: opts[:cache_dir])
      meta = MetadataIndex.new(db_path)
      unless meta.built?
        meta.close
        print_error("Metadata index not found for this dump.")
        print_info_message("Build it first with: wp2txt --build-index -L #{opts[:lang]}")
        return CliUI::EXIT_ERROR
      end

      dump_name = meta.stats[:dump_name]
      dump_date = dump_name[/\d{8}\z/]
      meta.close

      source = opts[:langlinks_file] || begin
        print_header("Downloading langlinks for '#{opts[:lang]}' (#{dump_date})")
        manager.download_langlinks(date: dump_date)
      end

      langs = opts[:langlinks_langs]&.split(",")&.map(&:strip)&.reject(&:empty?)
      langs = nil if langs&.empty?

      print_mode_banner("Import Langlinks", {
        "Source" => File.basename(source),
        "Metadata DB" => db_path,
        "Languages" => langs ? langs.join(",") : "all"
      })

      importer = LanglinksImporter.new(db_path, cache_dir: opts[:cache_dir])
      time_start = Time.now
      last_report = Time.now
      result = importer.import!(source, langs: langs, force: opts[:update_cache]) do |rows|
        now = Time.now
        if !quiet? && now - last_report >= DEFAULT_PROGRESS_INTERVAL
          last_report = now
          puts pastel.dim(format("  [%s] %d rows imported", now.strftime("%H:%M:%S"), rows))
        end
      end

      if result[:status] == :already_imported
        print_success("Langlinks already imported (at #{result[:imported_at]}, #{result[:row_count]} rows).")
        print_info_message("Use -U/--update-cache to re-import.")
      else
        print_success("Langlinks imported: #{result[:row_count]} rows in #{format_duration(Time.now - time_start)}")
        prov = result[:provenance]
        print_info("Source", prov[:source].to_s)
        print_info("Languages", prov[:lang_filter].to_s)
        if result[:skipped_invalid].to_i.positive?
          print_warning("Skipped #{result[:skipped_invalid]} rows containing invalid UTF-8 bytes (recorded as langlinks_skipped_invalid)")
        end
        (result[:sanity] || []).each do |check|
          msg = format("join check ll_lang=%s: %d/%d titles found in %s (%.1f%%)",
                       check[:lang], check[:matched], check[:sampled],
                       check[:against], check[:match_rate] * 100)
          if check[:warning]
            print_warning("#{msg} — below 90%; title normalization may mismatch")
          else
            print_info_message(msg)
          end
        end
      end
      CliUI::EXIT_SUCCESS
    rescue ArgumentError, Wp2txt::Error => e
      print_error(e.message)
      CliUI::EXIT_ERROR
    end

    # Import each article's page properties from the page_props dump of the
    # same date as the metadata index
    def run_import_page_props(opts)
      db_path, dump_date, manager = built_index_for(opts)
      return CliUI::EXIT_ERROR unless db_path

      source = opts[:page_props_file] || begin
        print_header("Downloading page_props for '#{opts[:lang]}' (#{dump_date})")
        manager.download_page_props(date: dump_date)
      end
      print_mode_banner("Import Page Properties", { "Source" => File.basename(source), "Metadata DB" => db_path })

      time_start = Time.now
      result = PagePropsImporter.new(db_path).import!(source, force: opts[:update_cache])
      if result[:status] == :already_imported
        print_success("Page properties already imported (at #{result[:imported_at]}, #{result[:row_count]} pages).")
        print_info_message("Use -U/--update-cache to re-import.")
      else
        print_success("Page properties imported: #{result[:row_count]} pages in #{format_duration(Time.now - time_start)}")
        provenance = result[:provenance]
        print_info("Properties", "#{provenance[:qid_count]} QIDs, #{provenance[:disambiguation_count]} disambiguation flags, " \
                                 "#{provenance[:sort_key_count]} sort keys; #{provenance[:skipped_invalid_sort_keys]} invalid sort keys skipped")
        print_info("SHA-256", result[:provenance][:source_sha256].to_s)
      end
      CliUI::EXIT_SUCCESS
    rescue ArgumentError, Wp2txt::Error => e
      print_error(e.message)
      CliUI::EXIT_ERROR
    end

    # Count incoming links to every article and store them in the metadata index
    def run_count_links(opts)
      db_path, _dump_date, manager = built_index_for(opts)
      return CliUI::EXIT_ERROR unless db_path

      multistream = manager.cached_multistream_path
      stream_offsets, = load_stream_offsets(manager.cached_index_path, opts)
      num_processes = opts[:num_procs] || MemoryMonitor.optimal_processes
      print_mode_banner("Count Incoming Links", {
        "Dump" => File.basename(multistream), "Streams" => stream_offsets.size.to_s,
        "Processes" => num_processes.to_s
      })

      time_start = Time.now
      last_report = Time.now
      result = LinkCounter.new(multistream, stream_offsets, db_path: db_path,
                                                           num_processes: num_processes).count! do |done, total|
        now = Time.now
        if !quiet? && (now - last_report >= DEFAULT_PROGRESS_INTERVAL || done == total)
          last_report = now
          puts pastel.dim(format("  [%s] %d/%d batches", now.strftime("%H:%M:%S"), done, total))
        end
      end
      print_success("Incoming links counted for #{result[:articles]} articles " \
                    "(#{result[:with_inlinks]} linked at least once) in #{format_duration(Time.now - time_start)}")
      CliUI::EXIT_SUCCESS
    rescue ArgumentError, Wp2txt::Error => e
      print_error(e.message)
      CliUI::EXIT_ERROR
    end

    # The metadata index of the cached dump for --lang, or nil with an error printed
    # @return [Array(String, String, DumpManager)] [db_path, dump_date, manager]
    def built_index_for(opts)
      manager = dump_manager(opts)
      multistream = manager.cached_multistream_path
      unless File.exist?(multistream)
        print_error("No cached dump found for '#{opts[:lang]}'.")
        print_info_message("Download and index it with: wp2txt --build-index -L #{opts[:lang]}")
        return nil
      end

      db_path = MetadataIndex.path_for(multistream, cache_dir: opts[:cache_dir])
      meta = MetadataIndex.new(db_path)
      unless meta.built?
        meta.close
        print_error("Metadata index not found for this dump.")
        print_info_message("Build it first with: wp2txt --build-index -L #{opts[:lang]}")
        return nil
      end
      dump_date = meta.stats[:dump_name][/\d{8}\z/]
      meta.close
      [db_path, dump_date, manager]
    end

    # Query the metadata index and print matching article titles
    def run_find_articles(opts)
      multistream_path, = resolve_dump_paths(opts, download: false)
      return CliUI::EXIT_ERROR unless multistream_path

      db_path = MetadataIndex.path_for(multistream_path, cache_dir: opts[:cache_dir])
      meta = MetadataIndex.new(db_path)

      unless meta.built?
        print_error("Metadata index not found for this dump.")
        print_info_message("Build it first with: wp2txt --build-index #{opts[:lang] ? "-L #{opts[:lang]}" : "-i #{opts[:input]}"}")
        return CliUI::EXIT_ERROR
      end

      unless meta.valid_for?(multistream_path)
        print_warning("Metadata index was built from a different version of this dump. Consider re-running --build-index.")
      end

      filters = {
        category: opts[:in_category],
        depth: opts[:in_category] ? opts[:depth] : 0,
        has_section: opts[:has_section],
        use_aliases: !opts[:no_section_aliases],
        alias_file: opts[:alias_file],
        title_match: opts[:title_match]
      }

      total = meta.count_articles(**filters)
      titles = meta.find_articles(**filters, limit: opts[:limit])
      dump_name = meta.stats[:dump_name]
      meta.close

      if opts[:format].to_s.downcase == "json"
        puts JSON.generate({ dump: dump_name, total: total, returned: titles.size, titles: titles })
      else
        titles.each { |t| puts t }
        $stderr.puts pastel.dim("# #{titles.size} of #{total} matching articles (dump: #{dump_name})")
      end
      CliUI::EXIT_SUCCESS
    end

    private

    def print_index_stats(stats)
      return unless stats && !quiet?

      print_info("Dump", stats[:dump_name].to_s)
      print_info("Pages", stats[:page_count].to_s)
      print_info("Articles", stats[:article_count].to_s)
      print_info("Categories", stats[:category_count].to_s)
      print_info("Sections", stats[:section_count].to_s)
      print_info("Size", format_size(stats[:db_size]))
    end

    # The dump manager for --lang, honoring --dump-date and --update-cache
    def dump_manager(opts)
      DumpManager.new(opts[:lang], cache_dir: opts[:cache_dir], dump_expiry_days: CLI.config.dump_expiry_days,
                                   dump_date: opts[:dump_date], update: opts[:update_cache])
    end

    # Resolve [multistream_path, index_path] from --lang (cached dump) or --input.
    # Returns [nil, nil] after printing an error when files cannot be located.
    def resolve_dump_paths(opts, download: false)
      if opts[:lang]
        manager = dump_manager(opts)
        multistream = manager.cached_multistream_path
        index = manager.cached_index_path
        if download
          # Fetches what is missing, and checks (or replaces) what is cached
          print_header("Dump files for '#{opts[:lang]}' (#{manager.latest_dump_date})")
          manager.download_index
          manager.download_multistream
          # The shared names the indexes are built from must name this version's files
          manager.align_cached_names!
        elsif !(File.exist?(multistream) && File.exist?(index))
          print_error("No cached dump found for '#{opts[:lang]}'.")
          print_info_message("Download and index it with: wp2txt --build-index -L #{opts[:lang]}")
          return [nil, nil]
        elsif (mismatched = manager.mismatched_cached_files).any?
          print_error("Cached files do not match dump version #{manager.latest_dump_date}: #{mismatched.join(', ')}")
          print_info_message("Fetch them again with: wp2txt --build-index -L #{opts[:lang]}")
          return [nil, nil]
        end
        [multistream, index]
      else
        multistream = opts[:input]
        index = locate_index_file(multistream)
        unless index
          print_error("Could not find the multistream index file for #{multistream}")
          print_info_message("Expected e.g. #{File.basename(multistream).sub(/multistream\.xml\.bz2\z/, 'multistream-index.txt.bz2')} next to the dump.")
          return [nil, nil]
        end
        [multistream, index]
      end
    end

    def locate_index_file(multistream_path)
      candidates = [
        multistream_path.sub(/multistream\.xml\.bz2\z/, "multistream-index.txt.bz2"),
        multistream_path.sub(/\.xml\.bz2\z/, "-index.txt.bz2"),
        multistream_path.sub(/\.xml\.bz2\z/, "-index.txt")
      ].uniq
      candidates.find { |c| c != multistream_path && File.exist?(c) }
    end
  end
end
