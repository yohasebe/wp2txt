# frozen_string_literal: true

require_relative "multistream"
require_relative "cli"
require_relative "extraction_run"

module Wp2txt
  # Article extraction utilities for WpApp
  module Extractor
    # Exit codes
    EXIT_SUCCESS = ExtractionRun::EXIT_SUCCESS
    EXIT_ERROR = ExtractionRun::EXIT_ERROR
    EXIT_PARTIAL = ExtractionRun::EXIT_PARTIAL

    # Extract specific articles by title
    def extract_specific_articles(opts)
      lang = opts[:lang]
      cache_dir = opts[:cache_dir]
      article_titles = requested_titles(opts)
      app_config = Wp2txt::CLI.config
      total_steps = 4
      start_time = Time.now

      # Mode banner
      articles_display = article_titles.size > 3 ? "#{article_titles.first(3).join(', ')}... (#{article_titles.size} total)" : article_titles.join(", ")
      print_mode_banner("Article Extraction", {
        "Language" => lang,
        "Articles" => articles_display,
        "Output" => opts[:output_dir]
      })

      # Create dump manager
      manager = Wp2txt::DumpManager.new(
        lang,
        cache_dir: cache_dir,
        dump_expiry_days: app_config.dump_expiry_days,
        dump_date: opts[:dump_date],
        update: opts[:update_cache]
      )

      # Step 1: Download index
      print_header("Downloading index", step: 1, total_steps: total_steps)
      index_path = manager.download_index
      normalizer = title_normalizer(manager, index_path)
      requests = normalize_requests(article_titles, normalizer)

      # Step 2: Load index and find articles
      print_header("Locating articles", step: 2, total_steps: total_steps)
      index = title_index(index_path, cache_dir, lookup_titles(requests), identity: manager.snapshot.index_file.sha1)
      puts

      run = ExtractionRun.new(requests.keys, output_dir: opts[:output_dir], base_name: "#{lang}wiki_articles",
                                             source: dump_source(manager))
      format = opts[:format].to_s.downcase.to_sym
      config = build_extraction_config(opts, format, manager)

      # Steps 3 and 4: fetch the ranges holding the articles, then extract them
      print_header("Extracting articles", step: 3, total_steps: total_steps)
      writer = nil
      begin
        writer = staged_writer(run, opts, format)
        extract_requests(manager, index_path, index, requests, run, writer, config,
                         normalizer: normalizer, follow_redirects: !opts[:no_follow_redirects]) do |title, result|
          print_extraction_result(title, result)
        end
        output_files = writer.close
      rescue Wp2txt::FileIOError, SystemCallError => e
        return abandon_run(run, writer, e)
      end

      finish_run(run, output_files, "Total time" => format_duration(Time.now - start_time))
    end

    # What the manifest records about the dump: its version, and how it was
    # chosen (asked for, checked recently, checked now, or cached when offline)
    def dump_source(manager)
      manager.snapshot.to_h.merge(chosen: manager.snapshot_origin.to_s)
    end

    # Titles from --articles (comma-separated) or --articles-file (one per line)
    def requested_titles(opts)
      titles = if opts[:articles_file]
                 File.readlines(opts[:articles_file], chomp: true, encoding: "UTF-8")
                     .map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
               else
                 Wp2txt::CLI.parse_article_list(opts[:articles])
               end
      titles.uniq
    end

    # The normalizer for titles of this dump, from the siteinfo in its first stream
    def title_normalizer(manager, index_path)
      offsets = Wp2txt.each_index_line(index_path).lazy.map { |offset, _id, _title| offset }.uniq.first(2)
      header_end = offsets.first.to_i.positive? ? offsets.first : offsets[1]
      raise SnapshotError, "the index #{File.basename(index_path)} is empty" unless header_end

      Wp2txt::TitleNormalizer.new(manager.site_info(header_end))
    end

    # Requested titles, each with the title to look up: normalized the way
    # MediaWiki does. Titles that normalize alike are one request, unless the
    # normalization upper-cased a non-ASCII letter (Ruby may map it unlike
    # MediaWiki) or they are listed pages with different IDs; those stay
    # apart, and share the article if they do come to the same one.
    # @param ids [Hash{String => Integer}, nil] page IDs of listed titles
    # @return [Hash{String => String}] requested title => normalized title
    def normalize_requests(titles, normalizer, ids: nil)
      first_by_normalized = {}
      titles.each_with_object({}) do |title, requests|
        normalized = normalizer.normalize(title)
        earlier = first_by_normalized[normalized]
        next if earlier && !normalizer.uncertain_case?(title) && !normalizer.uncertain_case?(earlier) &&
                (ids.nil? || ids[earlier] == ids[title])

        first_by_normalized[normalized] ||= title
        requests[title] = normalized
      end
    end

    # Titles to look for: the normalized ones and, as typed, those that differ
    # (Ruby's case mapping does not always match MediaWiki's)
    def lookup_titles(requests)
      (requests.values + requests.keys).uniq
    end

    # A built SQLite cache answers at once; otherwise the index is read only
    # until every title is found, keeping just those titles
    def title_index(index_path, cache_dir, titles, identity: nil)
      cache = Wp2txt::IndexCache.new(index_path, cache_dir: cache_dir, identity: identity)
      if cache.valid?
        puts "  Index cache: #{File.basename(cache.cache_path)}"
        return Wp2txt::LazyTitleIndex.new(cache)
      end

      index = Wp2txt::MultistreamIndex.new(index_path, use_cache: false, target_titles: titles)
      puts "  Early termination: found all #{titles.size} titles" if index.early_terminated?
      index
    end

    # The index of a dump as a SQLite cache, building the cache when needed
    def lazy_index(index_path, cache_dir, identity: nil)
      cache = Wp2txt::IndexCache.new(index_path, cache_dir: cache_dir, identity: identity)
      if cache.valid?
        puts "  Index cache: #{File.basename(cache.cache_path)}"
      else
        count = cache.build! do |n|
          next unless (n % INDEX_PROGRESS_THRESHOLD).zero?

          print "\r  Indexed #{n / 1_000_000.0}M entries..."
          $stdout.flush
        end
        puts "\r  Index cache built (#{count} entries)"
      end
      Wp2txt::LazyTitleIndex.new(cache)
    end

    # Writer for a run: files go to the run's staging directory and are
    # published with the manifest once every article has been handled
    def staged_writer(run, opts, format)
      OutputWriter.new(
        output_dir: run.staging_dir,
        base_name: run.base_name,
        format: format,
        file_size_mb: opts[:file_size]
      )
    end

    # Locate, read, format and write requested articles, recording a result
    # for every request. A redirect is followed one step (unless
    # follow_redirects is false): the article it points to is written under
    # the requested title. Requests that come to the same article share one
    # reading of it, and the article is written once.
    # @param requests [Hash{String => String}] requested title => title to look up
    # @param ids [Hash{String => Integer}, nil] page IDs the requests must match
    # @yield [requested_title, result] once each request has its result
    def extract_requests(manager, index_path, index, requests, run, writer, config,
                         normalizer:, follow_redirects: true, ids: nil, num_processes: 1, &report)
      assignments = locate_requests(index, requests, run, ids, &report)
      redirects = read_requests(manager, index, assignments, run, writer, config,
                                stage: follow_redirects ? :first : :as_is, num_processes: num_processes, &report)
      return if redirects.empty?

      targets = {}
      redirects.each do |requested, target|
        target_title, section = target.split("#", 2)
        run.results[requested][:redirect_section] = section if section && !section.empty?
        resolved = normalizer.parse(target_title)
        if target_title.strip.empty?
          run.failed(requested, :redirect_unresolved, "cycle: #{target}")
        elsif Wp2txt::SiteInfo::VIRTUAL_NAMESPACES.include?(resolved.namespace_id)
          run.failed(requested, :redirect_unresolved, "foreign: #{target}")
        elsif resolved.text == run.results[requested][:title]
          run.failed(requested, :redirect_unresolved, "cycle: #{target}")
        else
          (targets[resolved.text] ||= []) << requested
          next
        end
        report&.call(requested, run.results[requested])
      end
      return if targets.empty?

      # Without the SQLite cache, a second scan looks for just these titles
      target_index = if index.respond_to?(:find_by_titles)
                       index
                     else
                       Wp2txt::MultistreamIndex.new(index_path, use_cache: false, target_titles: targets.keys,
                                                                show_progress: false)
                     end
      found = lookup(target_index, targets.keys)
      target_assignments = {}
      targets.each do |target, requesters|
        entry = found[target]
        requesters.each do |requested|
          if entry
            run.located(requested, as: entry[:title])
            run.results[requested][:redirect] = target
            (target_assignments[entry] ||= []) << requested
          else
            run.failed(requested, :redirect_unresolved, "missing: #{target}")
            report&.call(requested, run.results[requested])
          end
        end
      end
      read_requests(manager, target_index, target_assignments, run, writer, config,
                    stage: :target, num_processes: num_processes, &report)
    end

    # @return [Hash{String => Hash}] entries for the titles found
    def lookup(index, titles)
      return index.find_by_titles(titles) if index.respond_to?(:find_by_titles)

      titles.filter_map { |t| (entry = index.find_by_title(t)) && [t, entry] }.to_h
    end

    # Look requests up in the index, by page ID first when one is given
    # @return [Hash{Hash => Array<String>}] index entry => requests it answers
    def locate_requests(index, requests, run, ids)
      found = lookup(index, (requests.values + requests.keys).uniq)
      by_id = ids && index.respond_to?(:find_by_ids) ? index.find_by_ids(ids.values.compact) : {}
      requests.each_with_object({}) do |(requested, title), assignments|
        page_id = ids&.dig(requested)
        entry = by_id[page_id] if page_id
        entry ||= found[title] || found[requested]
        if entry && page_id && entry[:page_id] != page_id
          run.failed(requested, :identity_mismatch, "page #{page_id} is not in the dump; #{entry[:title]} is page #{entry[:page_id]}")
        elsif entry
          run.located(requested, as: entry[:title])
          (assignments[entry] ||= []) << requested
          next
        else
          run.failed(requested, :not_found, title == requested ? nil : "looked up as #{title}")
        end
        yield requested, run.results[requested] if block_given?
      end
    end

    # Read the articles of index entries and write them for the requests they
    # answer. In the :first stage, a redirect is not written but returned, to
    # be followed; in the :target stage (articles redirected to), a redirect
    # means a chain, which is not followed; :as_is writes redirects as they are.
    # @return [Hash{String => String}] request => redirect target, in the :first stage
    def read_requests(manager, index, assignments, run, writer, config, stage:, num_processes: 1, &block)
      return {} if assignments.empty?

      redirects = {}
      offsets = assignments.keys.map { |e| e[:offset] }.uniq.sort
      reader = Wp2txt::MultistreamReader.new(stream_source(manager, index, offsets), index)
      procs = assignments.size > 50 && offsets.size > 1 ? [num_processes, offsets.size].min : 1
      # Forked readers must not inherit unwritten output: they would write it again
      reader.each_entry_result(assignments.keys, num_processes: procs, before_fork: -> { writer.flush }) do |entry, page, error|
        process_entry_result(entry, page, error, assignments, run, writer, config, stage, redirects, &block)
      end
      redirects
    ensure
      reader&.close
    end

    # Record (and write) the result of one index entry for the requests it answers
    def process_entry_result(entry, page, error, assignments, run, writer, config, stage, redirects)
      assignments[entry].each do |requested|
        if error
          run.failed(requested, error[:reason], error[:message])
        elsif page.nil?
          run.failed(requested, :index_mismatch)
        elsif page[:id] != entry[:page_id]
          run.failed(requested, :index_mismatch, "the index says page #{entry[:page_id]}; the dump has page #{page[:id]}")
        elsif page[:redirect] && stage == :first
          redirects[requested] = page[:redirect]
          next
        elsif page[:redirect] && stage == :target
          run.failed(requested, :redirect_unresolved, "chain: #{run.results[requested][:redirect]} -> #{page[:redirect]}")
        elsif !page[:text_available]
          run.failed(requested, :text_unavailable)
        elsif (earlier = run.written_for(page[:id]))
          run.written_as(requested, earlier)
        else
          run.results[requested][:redirect] ||= page[:redirect] if page[:redirect]
          if write_article(page, requested, writer, config)
            run.written(requested, page_id: page[:id])
          else
            run.skipped_empty(requested)
          end
        end
        yield requested, run.results[requested] if block_given?
      end
    end

    # Format and write one article for a request
    # @return [Boolean] whether anything was written
    def write_article(page, requested, writer, config)
      article = Article.new(page[:text], page[:title], !config[:marker])
      set_source_fields(article, page[:id], page[:revision_id], page[:text], config)
      result = format_article(article, config)
      if result.is_a?(Hash) && requested != page[:title]
        result = result.each_with_object({}) do |(key, value), out|
          out[key] = value
          out["requested_title"] = requested if key == "title"
        end
      end
      writer.write(result)
    end

    def print_extraction_result(title, result)
      case result[:status]
      when :written then print_list_item(title, status: :success)
      when :skipped_empty then print_list_item("#{title} (skipped: empty)", status: :pending)
      else print_list_item("#{title} (#{result[:reason].to_s.tr('_', ' ')})", status: :error)
      end
    end

    # Publish the output and manifest of a run, report on it, and return the
    # exit code that follows from its results
    def finish_run(run, output_files, timings = {})
      published = run.publish!(output_files)
      exit_code = run.exit_code
      c = run.counts
      status = { ExtractionRun::EXIT_SUCCESS => :success, ExtractionRun::EXIT_PARTIAL => :warning }
               .fetch(exit_code, :error)

      written = c[:records] == c[:written] ? c[:written].to_s : "#{c[:written]} (#{c[:records]} articles)"
      stats = { "Requested" => c[:requested].to_s, "Written" => written }
      stats["Skipped (empty)"] = c[:skipped_empty].to_s if c[:skipped_empty].positive?
      stats["Failed"] = c[:failed].to_s if c[:failed].positive?
      stats["Output files"] = published.size.to_s
      print_summary("Extraction Complete", stats.merge(timings), status: status)

      print_failures(run)
      unless run.listing_complete?
        puts unless quiet?
        print_warning("The list of titles is incomplete; titles it did not reach are not counted above.")
      end

      puts unless quiet?
      puts pastel.dim("Output files:") unless quiet?
      published.each { |f| print_list_item(f, status: :success) }
      print_list_item("#{run.manifest_path} (run #{run.run_id})", status: :success)
      exit_code
    rescue Wp2txt::FileIOError, SystemCallError => e
      run.discard_staging
      print_error("Could not write the output: #{e.message}")
      ExtractionRun::EXIT_ERROR
    end

    def print_failures(run)
      failures = run.failures
      return if failures.empty?

      # Warnings go to stderr; keep them after the summary already printed
      $stdout.flush
      puts unless quiet?
      print_warning("Not extracted (#{failures.size}):")
      failures.first(20).each do |r|
        print_list_item("#{r[:requested_title]}: #{r[:reason].to_s.tr('_', ' ')}", status: :error)
      end
      print_list_item("... #{failures.size - 20} more (see the manifest)", status: :error) if failures.size > 20
    end

    # Where to read the ranges holding the requested articles from: the cached
    # whole dump when it is known to be complete, otherwise just those ranges,
    # fetched into the stream store
    # @param index [MultistreamIndex] the index (possibly stopped early)
    # @param stream_offsets [Array<Integer>] start offsets of the ranges needed
    # @return [String, StreamStore] a source MultistreamReader can read
    def stream_source(manager, index, stream_offsets)
      full = manager.verified_full_dump
      if full
        puts "Using cached dump: #{File.basename(full)}"
        return full
      end

      all_offsets = index.stream_offsets
      last_end = index.respond_to?(:stream_end_offset) ? index.stream_end_offset : nil
      ranges = stream_offsets.map do |offset|
        i = all_offsets.index(offset)
        # Past the last offset the index knows: where it stopped, or the end of the file
        [offset, all_offsets[i + 1] || last_end || manager.snapshot.dump_file.size]
      end
      manager.fetch_streams(ranges)
    end

    # Show download estimate before confirmation
    # @param manager [DumpManager] The dump manager
    # @param app_config [Config] Application configuration
    # @return [Boolean] True if cache is stale and user should be warned
    def show_download_estimate(manager, app_config = nil)
      puts pastel.dim("Download status:")

      # Check index cache
      index_path = manager.cached_index_path
      index_cached = File.exist?(index_path)
      cache_is_stale = false

      if index_cached
        index_size = format_size(File.size(index_path))
        age_days = manager.cache_age_days
        mtime = manager.cache_mtime
        expiry_days = app_config&.dump_expiry_days || manager.dump_expiry_days

        # Format cache date
        cache_date_str = mtime ? mtime.strftime("%Y-%m-%d") : "unknown"

        # Check if stale
        cache_is_stale = age_days && age_days > expiry_days

        if cache_is_stale
          age_str = age_days >= 1 ? "#{age_days.round(0)} days ago" : "today"
          print_list_item("Index: #{pastel.yellow('cached')} (#{index_size}, #{cache_date_str} - #{age_str})", status: :warning)
          print_list_item("  Cache is older than #{expiry_days} days (recommended refresh)", status: :warning, indent: 2)
        else
          age_str = age_days && age_days >= 1 ? "#{age_days.round(0)} days ago" : "today"
          print_list_item("Index: #{pastel.green('cached')} (#{index_size}, #{cache_date_str} - #{age_str})", status: :success)
        end
      else
        print_list_item("Index: #{pastel.yellow('download required')}", status: :warning)
      end

      # Check multistream cache
      full_path = manager.cached_multistream_path
      full_cached = File.exist?(full_path)

      if full_cached
        dump_size = format_size(File.size(full_path))
        dump_date_str = File.mtime(full_path).strftime("%Y-%m-%d")
        dump_age = ((Time.now - File.mtime(full_path)) / 86400).round(0)
        dump_age_str = dump_age >= 1 ? "#{dump_age} days ago" : "today"

        if cache_is_stale
          print_list_item("Dump: #{pastel.yellow('cached')} (#{dump_size}, #{dump_date_str} - #{dump_age_str})", status: :warning)
        else
          print_list_item("Dump: #{pastel.green('cached')} (#{dump_size}, #{dump_date_str} - #{dump_age_str})", status: :success)
        end
      else
        # Only the ranges holding the articles are fetched
        cached = manager.stream_store.size
        detail = cached.positive? ? "#{format_size(cached)} of ranges cached" : "only the ranges holding the articles"
        print_list_item("Dump: #{pastel.cyan('fetched in parts')} (#{detail})", status: :success)
      end

      if cache_is_stale
        puts
        print_warning("Cache is stale. Use --update-cache to force refresh.")
      end

      puts
      cache_is_stale
    end

    # Build config hash for article extraction
    # @param manager [DumpManager, nil] the run's dump manager, for page properties of its dump
    def build_extraction_config(opts, format, manager = nil)
      config = {
        format: format,
        num_procs: 1,  # Single-threaded for article extraction
        file_size: opts[:file_size],
        bz2_gem: opts[:bz2_gem]
      }

      %i[lead_terms title list heading table pre ref redirect multiline category category_only
         summary_only metadata_only marker extract_citations expand_templates].each do |opt|
        config[opt] = opts[opt]
      end
      # A redirect page extracted as itself says where it points
      config[:redirect] = true if opts[:no_follow_redirects]
      # Templates are read as the wiki of the dump reads them, and count
      # dates from the dump's date
      config[:lang] = opts[:lang]&.to_s
      config[:dump_date] = manager&.snapshot&.time

      # Page properties, when imported into the index of the full cached dump
      if format == :json && manager
        full_dump = manager.cached_multistream_path
        config[:page_properties] = load_page_properties(full_dump, opts[:cache_dir])
      end

      # Section extraction options
      %i[sections section_output min_section_length skip_empty
         alias_file no_section_aliases show_matched_sections].each do |opt|
        config[opt] = opts[opt]
      end

      # Parse sections string into array if provided
      if config[:sections].is_a?(String)
        config[:sections] = config[:sections].split(",").map(&:strip).reject(&:empty?)
      end

      config[:markers] = parse_markers_option(opts[:markers])
      config
    end

    # Extract articles from a Wikipedia category
    def extract_category_articles(opts)
      lang = opts[:lang]
      category = opts[:from_category]
      max_depth = opts[:depth]
      cache_dir = opts[:cache_dir]
      total_steps = 5
      start_time = Time.now

      # Mode banner
      print_mode_banner("Category Extraction", {
        "Language" => lang,
        "Category" => category,
        "Depth" => max_depth,
        "Output" => opts[:output_dir]
      })

      app_config = Wp2txt::CLI.config
      fetcher = Wp2txt::CategoryFetcher.new(lang, category, max_depth: max_depth)
      # Noted before the listing: a failure sets aside only the manifest that
      # was in place when this run began, never one published meanwhile
      start = ExtractionRun.new([], output_dir: opts[:output_dir], base_name: category_base_name(lang, category))

      # Step 1: List the category, once; the same listing is extracted below
      print_header("Listing category", step: 1, total_steps: total_steps)
      spinner = create_spinner("Fetching the category listing...")
      spinner.auto_spin
      begin
        listing = fetcher.fetch_listing
        spinner.success(pastel.green("Done!"))
      rescue Wp2txt::CategoryFetcher::IncompleteListing => e
        spinner.error(pastel.red("Incomplete!"))
        listing = e.listing
        unless opts[:allow_incomplete_category]
          print_error("#{e.message}. Nothing was extracted; use --allow-incomplete-category " \
                      "to extract the #{listing.articles.size} articles listed so far.")
          start.abandon! unless opts[:dry_run]
          return EXIT_ERROR
        end
        print_warning(e.message)
      rescue Wp2txt::CategoryFetcher::CategoryNotFound => e
        spinner.error(pastel.red("Failed!"))
        print_error(e.message)
        return EXIT_ERROR
      end

      show_category_preview(fetcher.preview_of(listing))
      if listing.articles.empty? && listing.complete
        return EXIT_SUCCESS if opts[:dry_run]
        refused = category_refusal(opts)
        return refused if refused

        return finish_empty_listing(opts, category, listing)
      end

      # One manager, so one dump version, for the whole run
      manager = Wp2txt::DumpManager.new(
        lang,
        cache_dir: cache_dir,
        dump_expiry_days: app_config.dump_expiry_days,
        dump_date: opts[:dump_date],
        update: opts[:update_cache]
      )
      show_download_estimate(manager, app_config)

      if opts[:dry_run]
        print_info_message("Dry run mode - no articles will be extracted.")
        return EXIT_SUCCESS
      end
      refused = category_refusal(opts)
      return refused if refused

      # Step 2: Download index
      print_header("Downloading index", step: 2, total_steps: total_steps)
      index_path = manager.download_index
      normalizer = title_normalizer(manager, index_path)

      # Step 3: Look titles up in the SQLite cache of the index, built line by
      # line on first use, instead of holding the whole index in memory
      print_header("Locating articles in dump", step: 3, total_steps: total_steps)
      index = lazy_index(index_path, cache_dir, identity: manager.snapshot.index_file.sha1)

      requests = normalize_requests(listing.articles.keys, normalizer, ids: listing.articles)
      run = ExtractionRun.new(requests.keys, output_dir: opts[:output_dir],
                                             base_name: category_base_name(lang, category),
                                             source: dump_source(manager))
      run.listing!(**listing_record(listing, category, max_depth))
      format = opts[:format].to_s.downcase.to_sym
      config = build_extraction_config(opts, format, manager)

      # Steps 4 and 5: fetch the ranges holding the articles, then extract them
      print_header("Extracting articles", step: 4, total_steps: total_steps)
      bar = create_progress_bar("  Processing", requests.size)
      extraction_start = Time.now
      writer = nil
      begin
        writer = staged_writer(run, opts, format)
        extract_requests(manager, index_path, index, requests, run, writer, config,
                         normalizer: normalizer, follow_redirects: !opts[:no_follow_redirects],
                         ids: listing.articles, num_processes: 4) { bar.advance }
        output_files = writer.close
      rescue Wp2txt::FileIOError, SystemCallError => e
        return abandon_run(run, writer, e)
      end
      bar.finish

      finish_run(run, output_files,
                 "Extraction time" => format_duration(Time.now - extraction_start),
                 "Total time" => format_duration(Time.now - start_time))
    end

    def show_category_preview(preview)
      print_subheader("Category Preview")
      print_info("Category", preview[:category])
      print_info("Depth", preview[:depth].to_s)
      puts

      unless preview[:subcategories].empty?
        puts pastel.dim("Categories scanned:")
        preview[:subcategories].each do |subcat|
          print_list_item("#{subcat[:name]} (#{subcat[:article_count]} articles)")
        end
        puts
      end

      puts pastel.dim("Summary:")
      print_info("Subcategories", preview[:total_subcategories].to_s, indent: 1)
      print_info("Total articles", pastel.bold(preview[:total_articles].to_s), indent: 1)
      puts

      return unless preview[:total_articles] > 1000

      print_warning("Large category with #{preview[:total_articles]} articles.")
      puts pastel.yellow("  Extraction may take a long time and require significant disk space.")
      puts
    end

    # @return [Integer, nil] the exit code when the extraction does not go on
    def category_refusal(opts)
      return nil if opts[:yes]

      unless $stdin.tty?
        print_error("Interactive confirmation required.")
        puts pastel.red("  Use --yes to skip confirmation when running non-interactively.")
        return EXIT_ERROR
      end
      return nil if confirm?("Proceed with extraction?")

      puts "Extraction cancelled."
      EXIT_SUCCESS
    end

    # What the manifest records about a category listing
    def listing_record(listing, category, depth)
      {
        complete: listing.complete,
        category: category,
        depth: depth,
        categories: listing.categories.size,
        started_at: listing.started_at&.iso8601,
        finished_at: listing.finished_at&.iso8601,
        error: listing.error
      }.compact
    end

    def category_base_name(lang, category)
      "#{lang}wiki_#{sanitize_filename(category)}"
    end

    # A category that holds no articles is a complete, empty result: it gets a
    # manifest like any other, replacing the output of an earlier run
    def finish_empty_listing(opts, category, listing)
      run = ExtractionRun.new([], output_dir: opts[:output_dir], base_name: category_base_name(opts[:lang], category),
                                  source: { lang: opts[:lang].to_s })
      run.listing!(**listing_record(listing, category, opts[:depth]))
      finish_run(run, [])
    end

    # Stop a run whose output could not be written
    def abandon_run(run, writer, error)
      begin
        writer&.close
      rescue StandardError
        nil
      end
      run.abandon!
      print_error("Could not write the output: #{error.message}")
      ExtractionRun::EXIT_ERROR
    end

    # Sanitize category name for use in filename
    def sanitize_filename(name)
      name.gsub(%r{[/\\:*?"<>|]}, "_").gsub(/\s+/, "_").slice(0, 50)
    end
  end
end
