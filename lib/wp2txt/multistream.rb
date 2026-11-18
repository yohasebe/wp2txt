# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "uri"
require "openssl"
require "parallel"
require "set"
require "digest"
require "securerandom"
require "time"
require_relative "constants"
require_relative "bz2_stream"
require_relative "dump_snapshot"
require_relative "stream_store"
require_relative "site_info"
require_relative "index_cache"
require_relative "category_cache"

module Wp2txt
  # Maximum number of retries for transient network errors
  MAX_HTTP_RETRIES = 3

  # HTTPS-aware HTTP GET helper with proper SSL verification and retry
  # @param uri [URI] The URI to request
  # @param timeout [Integer] Timeout in seconds
  # @param retries [Integer] Maximum number of retries on transient errors
  # @return [Net::HTTPResponse] The HTTP response
  def self.ssl_safe_get(uri, timeout: DEFAULT_HTTP_TIMEOUT, retries: MAX_HTTP_RETRIES)
    attempts = 0
    begin
      attempts += 1
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == "https")
      http.open_timeout = timeout
      http.read_timeout = timeout

      if http.use_ssl?
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      end

      request = Net::HTTP::Get.new(uri)
      http.request(request)
    rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, Errno::ECONNRESET,
           Errno::ECONNREFUSED, Errno::EHOSTUNREACH, OpenSSL::SSL::SSLError => e
      if attempts <= retries
        delay = 2**attempts # Exponential backoff: 2, 4, 8 seconds
        warn "  Network error (attempt #{attempts}/#{retries + 1}): #{e.message}. Retrying in #{delay}s..."
        sleep delay
        retry
      end
      raise
    end
  end
  # Manages multistream index for random access to Wikipedia dumps
  # Supports SQLite caching for fast repeated access
  class MultistreamIndex
    attr_reader :index_path, :entries_by_title, :entries_by_id, :stream_offsets

    # Initialize index with optional SQLite caching and early termination
    # @param index_path [String] Path to the bz2 index file
    # @param use_cache [Boolean] Whether to use SQLite cache (default: true)
    # @param cache_dir [String, nil] Directory for SQLite cache (default: ~/.wp2txt/cache)
    # @param target_titles [Array<String>, nil] If provided, stop parsing when all titles found
    # @param show_progress [Boolean] Whether to show progress during parsing (default: true)
    def initialize(index_path, use_cache: true, cache_dir: nil, target_titles: nil, show_progress: true)
      @index_path = index_path
      @entries_by_title = {}
      @entries_by_id = {}
      @stream_offsets = []
      @show_progress = show_progress
      @target_titles = target_titles ? Set.new(target_titles) : nil
      @found_targets = Set.new if @target_titles

      # Try to load from cache first
      if use_cache && @target_titles.nil?
        @cache = IndexCache.new(index_path, cache_dir: cache_dir)
        if load_from_cache
          return
        end
      else
        @cache = nil
      end

      # Parse index file
      load_index

      # Save to cache for future use (only if full parse completed)
      if @cache && @target_titles.nil?
        save_to_cache
      end
    end

    # Check if this index was loaded from cache
    def loaded_from_cache?
      @loaded_from_cache == true
    end

    # Check if early termination was triggered
    def early_terminated?
      @early_terminated == true
    end

    # Where the stream holding the last found article ends. Scanning stops as
    # soon as every target is found, so without this the reader cannot tell how
    # far that stream extends and would read the dump to its end.
    attr_reader :stream_end_offset

    def find_by_title(title)
      @entries_by_title[title]
    end

    def find_by_id(page_id)
      @entries_by_id[page_id]
    end

    # Get all articles in a specific stream (by byte offset)
    def articles_in_stream(byte_offset)
      @entries_by_title.values.select { |e| e[:offset] == byte_offset }
    end

    # Get stream offset for a given article
    def stream_offset_for(title)
      entry = find_by_title(title)
      entry ? entry[:offset] : nil
    end

    # Get N random articles
    def random_articles(count)
      @entries_by_title.keys.sample(count)
    end

    # Get first N articles
    def first_articles(count)
      @entries_by_title.keys.first(count)
    end

    # Total number of articles
    def size
      @entries_by_title.size
    end

    private

    def load_from_cache
      return false unless @cache&.valid?

      print "  Loading index from cache..." if @show_progress
      $stdout.flush

      data = @cache.load
      return false unless data

      @entries_by_title = data[:entries_by_title]
      @entries_by_id = data[:entries_by_id]
      @stream_offsets = data[:stream_offsets]
      @loaded_from_cache = true

      puts " #{@entries_by_title.size} entries loaded" if @show_progress
      true
    end

    def save_to_cache
      return unless @cache

      print "  Saving index to cache..." if @show_progress
      $stdout.flush

      @cache.save(@entries_by_title, @stream_offsets)

      puts " done" if @show_progress
    rescue StandardError => e
      puts " failed (#{e.message})" if @show_progress
      # Non-fatal: continue without cache
    end

    def load_index
      return unless File.exist?(@index_path)

      count = 0
      # Offset of the stream holding the last target, once every target is found:
      # the scan reads on only to learn where that stream ends
      last_stream = nil
      Wp2txt.each_index_line(@index_path) do |offset, page_id, title|
        if last_stream
          next if offset == last_stream

          @stream_end_offset = offset
          break
        end

        @stream_offsets << offset if @stream_offsets.empty? || @stream_offsets.last != offset
        # A targeted scan keeps only the targets: the full index of a large
        # wiki would take gigabytes of memory
        if @target_titles.nil? || @target_titles.include?(title)
          entry = { offset: offset, page_id: page_id, title: title }
          @entries_by_title[title] = entry
          @entries_by_id[page_id] = entry
        end

        if @target_titles&.include?(title)
          @found_targets << title
          if @found_targets.size == @target_titles.size
            @early_terminated = true
            last_stream = offset
            if @show_progress
              print "\r  Found all #{@target_titles.size} target articles"
              puts
            end
          end
        end

        count += 1
        if @show_progress && (count % INDEX_PROGRESS_THRESHOLD).zero?
          print "\r  Parsed #{count / 1_000_000.0}M entries..."
          $stdout.flush
        end
      end
      print "\r" + " " * 40 + "\r" if @show_progress && count >= INDEX_PROGRESS_THRESHOLD && !@early_terminated
    end
  end

  # Reads articles from multistream bz2 files
  class MultistreamReader
    # A single multistream bz2 stream holds about 100 pages; anything this large
    # past the last known offset is several streams, not one.
    MAX_TAIL_STREAM_BYTES = 64 * 1024 * 1024
    # Ranges each process reads per batch when reading in parallel
    RANGES_PER_PROCESS = 8

    attr_reader :multistream_path, :index

    # Initialize reader with multistream file and index
    # @param multistream_path [String] Path to the multistream bz2 file
    # @param index_or_path [MultistreamIndex, String] Either an existing index instance or path to index file
    # @param use_cache [Boolean] Whether to use SQLite cache for index (default: true, only used if index_or_path is a path)
    # @param cache_dir [String, nil] Directory for SQLite cache (only used if index_or_path is a path)
    def initialize(multistream_path, index_or_path, use_cache: true, cache_dir: nil)
      @multistream_path = multistream_path
      # Opened once: if the path is later given another file (a newer version
      # of the same date), this reader still reads the one it was given.
      # Forked readers share the descriptor; pread leaves its position alone.
      @dump_file = File.open(multistream_path, "rb") if multistream_path.is_a?(String) && File.file?(multistream_path)

      # Accept an existing index (or any object with the same lookup interface,
      # e.g. a lazy SQLite-backed one) or a path to create one
      if index_or_path.respond_to?(:find_by_title)
        @index = index_or_path
      else
        @index = MultistreamIndex.new(index_or_path, use_cache: use_cache, cache_dir: cache_dir)
      end
    end

    # Extract a single article by title
    # @return [Hash, nil] the page, or nil when the title is not indexed or
    #   its range holds no page of that title
    # @raise [StreamError] when the range cannot be read in full
    def extract_article(title)
      entry = @index.find_by_title(title)
      return nil unless entry

      pages_at(entry[:offset]).find { |page| page[:title] == title }
    end

    # Extract multiple articles (sequential)
    def extract_articles(titles)
      grouped = titles.group_by { |t| @index.stream_offset_for(t) }
      grouped.delete(nil)

      grouped.each_with_object({}) do |(offset, titles_in_stream), results|
        results.merge!(pages_by_title(offset, titles_in_stream))
      end
    end

    # Extract multiple articles in parallel (by stream)
    # @param titles [Array<String>] Article titles to extract
    # @param num_processes [Integer] Number of parallel processes (default: 4)
    # @return [Hash] Map of title => page data
    # @raise [StreamError] when a range cannot be read in full
    def extract_articles_parallel(titles, num_processes: 4)
      grouped = titles.group_by { |t| @index.stream_offset_for(t) }
      grouped.delete(nil) # Remove titles not found in index

      stream_results = Parallel.map(grouped.keys, in_processes: num_processes) do |offset|
        pages_by_title(offset, grouped[offset])
      end
      stream_results.reduce({}, :merge)
    end

    # Read the pages for index entries and report on every entry: yields
    # [entry, page, error]. The page is nil when its range was read in full but
    # holds no such page; error ({reason:, message:}) says why a range could not
    # be read, and then applies to every entry in it. Results come range by
    # range (in batches when reading in parallel), so the pages of all the
    # entries are never held at once.
    # @param entries [Array<Hash>] index entries with :title and :offset
    # @param num_processes [Integer] parallel processes (1 = in this process)
    # @param before_fork [Proc, nil] called before each batch is forked, e.g. to
    #   flush output the forked processes must not inherit
    def each_entry_result(entries, num_processes: 1, before_fork: nil, &block)
      return enum_for(:each_entry_result, entries, num_processes: num_processes, before_fork: before_fork) unless block

      grouped = entries.group_by { |e| e[:offset] }
      read_range = lambda do |offset|
        pages = pages_by_title(offset, grouped[offset].map { |e| e[:title] })
        grouped[offset].map { |e| [e, pages[e[:title]], nil] }
      rescue StreamError => e
        error = { reason: e.reason, message: e.message }
        grouped[offset].map { |entry| [entry, nil, error] }
      end

      if num_processes > 1 && grouped.size > 1
        grouped.keys.each_slice(num_processes * RANGES_PER_PROCESS) do |batch|
          before_fork&.call
          Parallel.flat_map(batch, in_processes: num_processes, &read_range).each { |result| block.call(*result) }
        end
      else
        grouped.each_key { |offset| read_range.call(offset).each { |result| block.call(*result) } }
      end
    end

    # Close the dump file the reader keeps open
    def close
      @dump_file&.close
      @dump_file = nil
    end

    # Iterate through all articles in a stream
    def each_article_in_stream(offset, &block)
      pages_at(offset).each(&block)
    end

    # Iterate through first N streams
    def each_article_in_first_streams(stream_count, &block)
      @index.stream_offsets.first(stream_count).each do |offset|
        each_article_in_stream(offset, &block)
      end
    end

    # The dump header (XML declaration, <mediawiki> and <siteinfo>) and the
    # closing </mediawiki> sit in streams of their own, but the header may
    # share a stream with the first pages, and the last index range runs to
    # the end of the file, so it holds the closing tag as well.
    HEADER_REGEX = %r{\A\s*(?:<\?xml[^>]*\?>\s*)?<mediawiki\b[^>]*>(?:\s*<siteinfo\b.*?</siteinfo>)?}m
    FOOTER_REGEX = %r{</mediawiki>\s*\z}

    # Parse the pages of one index range. Nothing is repaired: a page cut
    # short is an error, not a shorter page.
    # @raise [StreamError] when the pages are not well-formed XML
    # @param last [Boolean] whether this is the last range of the dump
    def self.parse_pages(xml, offset: nil, last: false)
      require "nokogiri"

      body = xml.scrub("\uFFFD").sub(HEADER_REGEX, "")
      body = body.sub(FOOTER_REGEX, "") if last
      doc = Nokogiri::XML("<pages>#{body}</pages>") { |config| config.strict.nonet.huge }
      doc.root.xpath("page").map { |node| page_from_node(node) }
    rescue Nokogiri::XML::SyntaxError => e
      raise StreamError.new("malformed pages in the range at offset #{offset}: #{e.message}", offset: offset)
    end

    def self.page_from_node(node)
      text_node = node.at_xpath("revision/text")
      {
        title: node.at_xpath("title")&.text,
        id: node.at_xpath("id")&.text&.to_i,
        ns: node.at_xpath("ns")&.text&.to_i,
        revision_id: node.at_xpath("revision/id")&.text&.to_i,
        redirect: node.at_xpath("redirect")&.[]("title"),
        text: text_node&.text || "",
        # A revision whose text was suppressed has <text deleted="deleted" />;
        # an article that is really empty has a plain <text />
        text_available: !text_node.nil? && text_node["deleted"].nil?
      }
    end

    private

    def pages_at(offset)
      next_offset = find_next_offset(offset)
      self.class.parse_pages(read_stream_at(offset, next_offset), offset: offset, last: next_offset.nil?)
    end

    def pages_by_title(offset, titles)
      wanted = titles.to_set
      pages_at(offset).each_with_object({}) do |page, found|
        found[page[:title]] = page if wanted.include?(page[:title])
      end
    end

    def read_stream_at(offset, next_offset)
      compressed_data = if @multistream_path.respond_to?(:read_range)
                          @multistream_path.read_range(offset, next_offset)
                        else
                          read_file_range(offset, next_offset)
                        end
      Wp2txt.decompress_bz2(compressed_data.to_s, offset: offset)
    end

    # Bytes of the range from offset up to the next stream start (or EOF)
    def read_file_range(offset, next_offset)
      file = @dump_file ||= File.open(@multistream_path, "rb")
      return file.pread(next_offset - offset, offset) if next_offset

      # Last stream of the dump: the rest of the file is that one stream.
      # A large remainder means the end was never recorded, and reading it
      # in one call fails outright on some platforms (EINVAL on macOS).
      remaining = file.size - offset
      if remaining > MAX_TAIL_STREAM_BYTES
        raise Wp2txt::Error, "cannot locate the end of the stream at offset #{offset} " \
                             "(#{remaining} bytes to end of file); the index may be incomplete"
      end
      remaining.positive? ? file.pread(remaining, offset) : ""
    end

    def find_next_offset(current_offset)
      offsets = @index.stream_offsets
      idx = offsets.index(current_offset)
      # A missing offset means a corrupt or empty stream index; returning nil
      # here would silently read gigabytes to EOF, so fail fast instead
      raise "Stream offset #{current_offset} not found in index (#{offsets.size} streams known)" unless idx

      return offsets[idx + 1] if idx + 1 < offsets.size

      @index.respond_to?(:stream_end_offset) ? @index.stream_end_offset : nil
    end
  end

  # Manages downloading and caching of dump files
  # Supports any Wikipedia language code (e.g., en, ja, de, fr, zh, ar, etc.)
  # Language metadata is stored in lib/wp2txt/data/language_metadata.json
  #
  # A manager works with one dump version (a DumpSnapshot), chosen once: the
  # date asked for, else the newest finished version (checked over the network
  # at most once every dump_expiry_days), else, offline, the newest one cached.
  # Every file it fetches is checked against that version before it is kept.
  class DumpManager
    DUMP_BASE_URL = "https://dumps.wikimedia.org"
    DEFAULT_CACHE_DIR = File.expand_path("~/.wp2txt/cache")

    # Legacy constant for backward compatibility
    CACHE_DIR = "tmp/dump_cache"

    # Newest dump dates looked at when searching for a finished version
    MAX_DATES_TRIED = 3
    # Attempts per fetch, the first one included, for transient failures only
    FETCH_ATTEMPTS = 4
    # Ranges fetched at the same time; the dump server answers more
    # simultaneous connections from one client with 429 Too Many Requests
    PARALLEL_FETCHES = 2
    # Adjacent ranges are fetched together up to this many bytes per request
    MAX_GROUP_BYTES = 64 * 1024 * 1024
    # Files at least this large show download progress
    PROGRESS_MIN_BYTES = 8 * 1024 * 1024

    NETWORK_ERRORS = [Net::OpenTimeout, Net::ReadTimeout, SocketError, EOFError, IOError,
                      Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH,
                      Errno::ETIMEDOUT, OpenSSL::SSL::SSLError, Wp2txt::NetworkError].freeze

    # A failure worth another attempt: a dropped connection, a short body, a 5xx
    class TransientFetchError < Wp2txt::NetworkError; end

    attr_reader :lang, :cache_dir, :dump_expiry_days

    class << self
      # Get default cache directory
      def default_cache_dir
        DEFAULT_CACHE_DIR
      end
    end

    # @param dump_date [String, nil] use this dump version (YYYYMMDD) instead of the newest
    # @param update [Boolean] check for the newest version now, even within dump_expiry_days
    def initialize(lang, cache_dir: nil, dump_expiry_days: nil, dump_date: nil, update: false)
      @lang = lang.to_sym
      @cache_dir = cache_dir || DEFAULT_CACHE_DIR
      @dump_expiry_days = dump_expiry_days || Wp2txt::DEFAULT_DUMP_EXPIRY_DAYS
      @dump_date = dump_date&.to_s
      @update = update
      FileUtils.mkdir_p(@cache_dir)
    end

    # Format bytes as human-readable string
    def format_size(bytes)
      Wp2txt.format_file_size(bytes)
    end

    # The dump version this manager works with, fixed for its lifetime
    # @return [DumpSnapshot]
    def snapshot
      @snapshot ||= select_snapshot
    end

    # Date of the dump version in use
    def latest_dump_date
      snapshot.date
    end

    # How the version in use was chosen, for messages: :requested, :recent, :checked, :offline
    attr_reader :snapshot_origin

    # Download multistream index file (or use the cached one once it checks out)
    # @return [String] the version's pinned path of the index
    def download_index(force: false)
      ensure_file(snapshot.index_file, cached_index_path, index_url, force: force, label: "index")
    end

    # Download the whole multistream dump file (or use the cached one once it checks out)
    # @return [String] the version's pinned path of the dump file
    def download_multistream(force: false)
      ensure_file(snapshot.dump_file, cached_multistream_path, multistream_url, force: force, label: "dump")
    end

    # Names of the cached index and dump files that are not this version's.
    # A shared name passes only when it names the file pinned for the version
    # (a file not yet pinned is checked, and pinned when it matches).
    # @return [Array<String>]
    def mismatched_cached_files
      [[snapshot.index_file, cached_index_path], [snapshot.dump_file, cached_multistream_path]].reject do |info, path|
        next false unless File.exist?(path)
        next pinned_file?(info, path) if usable_pin?(info)

        check_and_pin(info, path)
      end.map { |_, path| File.basename(path) }
    end

    # Give the cache's shared names (used by --build-index and MCP) to the
    # files pinned for this version, replacing names that held another
    # version's files. Each name changes by one rename.
    def align_cached_names!
      [[snapshot.index_file, cached_index_path], [snapshot.dump_file, cached_multistream_path]].each do |info, path|
        next unless usable_pin?(info)
        next if pinned_file?(info, path)

        link_atomically(pinned_path(info), path)
      end
    end

    # The cached whole dump, when it is known to be this version's complete
    # file. Checking an unrecorded one would mean hashing gigabytes, which
    # costs more than fetching the few ranges a targeted extraction needs.
    def verified_full_dump
      usable_pin?(snapshot.dump_file) ? pinned_path(snapshot.dump_file) : nil
    end

    # Ranges of this version's dump kept on disk
    def stream_store
      StreamStore.new(File.join(snapshot.dir(@cache_dir), "streams"), total_size: snapshot.dump_file.size)
    end

    # Fetch index ranges that are not stored yet. A range that cannot be
    # fetched is left out; reading it raises StreamUnavailableError.
    # @param ranges [Array<Array(Integer, Integer)>] [offset, end_offset (exclusive)]
    # @return [StreamStore]
    def fetch_streams(ranges)
      store = stream_store
      missing = ranges.uniq.sort.reject { |s, e| store.have?(s, e) }
      return store if missing.empty?

      total = missing.sum { |s, e| e - s }
      puts "Fetching #{missing.size} range(s) (#{format_size(total)}): #{multistream_url}"
      $stdout.flush
      failures = Queue.new
      queue = Queue.new
      range_groups(missing).each { |group| queue << group }
      workers = Array.new([PARALLEL_FETCHES, queue.size].min) do
        Thread.new do
          while (group = begin
            queue.pop(true)
          rescue ThreadError
            nil
          end)
            fetch_group(store, group, failures)
          end
        end
      end
      workers.each(&:join)
      until failures.empty?
        offset, message = failures.pop
        warn "  Could not fetch the range at offset #{offset}: #{message}"
      end
      store
    end

    # The dump's <siteinfo> (namespaces and their case rules), kept with the
    # version once read from the dump's first stream
    # @param header_end [Integer] where the stream holding the siteinfo ends
    # @return [SiteInfo]
    def site_info(header_end)
      path = File.join(snapshot.dir(@cache_dir), "siteinfo.xml")
      FileUtils.rm_f(path) if File.exist?(path) && !SiteInfo.parse(File.read(path)).valid?
      unless File.exist?(path)
        full = verified_full_dump
        data = full ? File.binread(full, header_end) : fetch_streams([[0, header_end]]).read_range(0, header_end)
        xml = Wp2txt.decompress_bz2(data, offset: 0)[%r{<siteinfo\b.*?</siteinfo>}m]
        raise SnapshotError, "#{@lang}wiki #{snapshot.date}: no siteinfo at the start of the dump" unless xml

        write_atomically(path, xml)
      end
      site = SiteInfo.parse(File.read(path))
      raise SnapshotError, "#{@lang}wiki #{snapshot.date}: the siteinfo at the start of the dump is incomplete" unless site.valid?

      site
    end

    # Get paths for cached files
    def cached_index_path
      File.join(@cache_dir, "#{@lang}wiki-#{latest_dump_date}-multistream-index.txt.bz2")
    end

    def cached_multistream_path
      File.join(@cache_dir, "#{@lang}wiki-#{latest_dump_date}-multistream.xml.bz2")
    end

    # URL of the langlinks dump for an explicit dump date
    def langlinks_url(date)
      wiki = "#{@lang}wiki"
      "#{DUMP_BASE_URL}/#{wiki}/#{date}/#{wiki}-#{date}-langlinks.sql.gz"
    end

    # Cache path of the langlinks dump for an explicit dump date
    def cached_langlinks_path(date)
      File.join(@cache_dir, "#{@lang}wiki-#{date}-langlinks.sql.gz")
    end

    def page_props_url(date)
      wiki = "#{@lang}wiki"
      "#{DUMP_BASE_URL}/#{wiki}/#{date}/#{wiki}-#{date}-page_props.sql.gz"
    end

    def cached_page_props_path(date)
      File.join(@cache_dir, "#{@lang}wiki-#{date}-page_props.sql.gz")
    end

    # Download the page_props dump for an explicit dump date (must match the index)
    def download_page_props(date:, force: false)
      path = cached_page_props_path(date)
      return path if File.exist?(path) && !force

      url = page_props_url(date)
      puts "Downloading page_props: #{url}"
      $stdout.flush
      download_file(url, path)
      path
    end

    # Download the langlinks dump for an explicit dump date. The date MUST
    # come from the built metadata index (not latest_dump_date) so the
    # imported links stay pinned to the indexed dump version.
    def download_langlinks(date:, force: false)
      path = cached_langlinks_path(date)
      if File.exist?(path) && !force
        puts "Langlinks already cached: #{File.basename(path)}"
        $stdout.flush
        return path
      end

      url = langlinks_url(date)
      puts "Downloading langlinks: #{url}"
      $stdout.flush
      download_file(url, path)
      path
    end

    # Check if cache is fresh (within configured days)
    def cache_fresh?(days = nil)
      days ||= @dump_expiry_days
      Wp2txt.file_fresh?(cached_index_path, days)
    end

    # Check if cache is stale (beyond configured expiry days)
    def cache_stale?
      !cache_fresh?
    end

    # Get cache age in days
    # Returns nil if no cache exists
    def cache_age_days
      Wp2txt.file_age_days(cached_index_path)
    end

    # Get cache modification time
    # Returns nil if no cache exists
    def cache_mtime
      path = cached_index_path
      return nil unless File.exist?(path)

      File.mtime(path)
    end

    # Get cache status information
    def cache_status
      {
        lang: @lang,
        cache_dir: @cache_dir,
        index_exists: File.exist?(cached_index_path),
        index_path: cached_index_path,
        index_size: File.exist?(cached_index_path) ? File.size(cached_index_path) : 0,
        multistream_exists: File.exist?(cached_multistream_path),
        multistream_path: cached_multistream_path,
        multistream_size: File.exist?(cached_multistream_path) ? File.size(cached_multistream_path) : 0,
        dump_date: (latest_dump_date rescue nil),
        fresh: cache_fresh?,
        age_days: cache_age_days,
        mtime: cache_mtime,
        expiry_days: @dump_expiry_days
      }
    end

    # Everything cached for this language: dumps, indexes built from them,
    # fetched ranges, and files set aside after failing a check
    def cache_entries
      self.class.lang_cache_entries(@cache_dir, @lang)
    end

    # Clear cache for this language
    def clear_cache!
      cache_entries.each { |path| FileUtils.rm_rf(path) }
    end

    # Clear all cache
    def self.clear_all_cache!(cache_dir = DEFAULT_CACHE_DIR)
      FileUtils.rm_rf(cache_dir) if File.exist?(cache_dir)
    end

    def self.lang_cache_entries(cache_dir, lang)
      Dir.glob(File.join(cache_dir, "#{lang}wiki-*"))
    end

    # Status for every cached language, read from the cache alone
    # @return [Hash{Symbol => Hash}]
    def self.all_cache_status(cache_dir = DEFAULT_CACHE_DIR)
      return {} unless File.exist?(cache_dir)

      langs = Dir.glob(File.join(cache_dir, "*wiki-*")).filter_map { |p| File.basename(p)[/\A([a-z][a-z_-]*)wiki-/, 1] }.uniq
      langs.sort.to_h { |lang| [lang.to_sym, cached_files_status(cache_dir, lang)] }
    end

    def self.cached_files_status(cache_dir, lang)
      entries = lang_cache_entries(cache_dir, lang)
      names = entries.map { |p| File.basename(p) }
      dates = names.filter_map { |n| n[/\A#{Regexp.escape(lang)}wiki-(\d{8})-/, 1] }.uniq.sort
      date = dates.last
      flat = ->(suffix) { File.join(cache_dir, "#{lang}wiki-#{date}-#{suffix}") }
      size_of = ->(path) { File.file?(path) ? File.size(path) : 0 }
      stream_dirs = entries.select { |p| File.directory?(p) && File.basename(p).match?(/-\d{8}-\h{12}\z/) }
      {
        dump_date: date,
        dates: dates,
        index_size: date ? size_of.(flat.("multistream-index.txt.bz2")) : 0,
        multistream_size: date ? size_of.(flat.("multistream.xml.bz2")) : 0,
        streams_size: stream_dirs.sum { |d| Dir.glob(File.join(d, "streams", "*.bz2")).sum { |f| File.size(f) } },
        legacy_partials: entries.select { |p| p.match?(/-multistream-\d+streams\.xml\.bz2\z/) },
        set_aside: entries.select { |p| p.include?(".bad-") },
        fresh: date ? Wp2txt.file_fresh?(flat.("multistream-index.txt.bz2"), DEFAULT_DUMP_EXPIRY_DAYS) : false
      }
    end

    private

    # --- choosing the version -------------------------------------------

    def select_snapshot
      if @dump_date
        @snapshot_origin = :requested
        return snapshot_for_date(@dump_date)
      end
      unless @update
        recent = recently_checked_snapshot
        if recent
          @snapshot_origin = :recent
          return recent
        end
      end
      begin
        snap = newest_finished_snapshot
        record_check(snap)
        @snapshot_origin = :checked
        snap
      rescue *NETWORK_ERRORS => e
        raise Wp2txt::NetworkError, "cannot reach #{DUMP_BASE_URL} (#{e.message})" if @update

        fallback = cached_snapshots.max_by(&:date)
        raise Wp2txt::NetworkError, "cannot reach #{DUMP_BASE_URL} and no dump version is cached for #{@lang} (#{e.message})" unless fallback

        warn "Cannot reach #{DUMP_BASE_URL} (#{e.message}); using the cached dump of #{fallback.date}"
        @snapshot_origin = :offline
        fallback
      end
    end

    # The version of a given date: the cached one when it is there (newest
    # check first), otherwise its status fetched now
    def snapshot_for_date(date)
      raise ArgumentError, "dump date must be YYYYMMDD: #{date}" unless date.match?(/\A\d{8}\z/)

      cached = cached_snapshots(date)
      unless cached.empty?
        record = read_check_record
        return cached.find { |s| s.id == record&.dig("snapshot") } || cached.max_by { |s| File.mtime(status_path(s)) }
      end

      snap = DumpSnapshot.parse(@lang, date, fetch_status(date))
      save_snapshot(snap)
    end

    def recently_checked_snapshot
      record = read_check_record
      return nil unless record

      checked_at = Time.parse(record["checked_at"].to_s)
      return nil if Time.now - checked_at > Wp2txt.days_to_seconds(@dump_expiry_days)

      cached_snapshots(record["date"].to_s).find { |s| s.id == record["snapshot"] }
    rescue ArgumentError
      nil
    end

    def newest_finished_snapshot
      reasons = []
      list_dump_dates.first(MAX_DATES_TRIED).each do |date|
        snap = DumpSnapshot.parse(@lang, date, fetch_status(date))
        return save_snapshot(snap)
      rescue SnapshotError => e
        reasons << e.message
      end
      raise SnapshotError, "no finished multistream dump among the newest #{MAX_DATES_TRIED} for #{@lang}wiki: #{reasons.join('; ')}"
    end

    # Versions cached for this language (optionally of one date), each read
    # back from its saved status
    def cached_snapshots(date = "*")
      Dir.glob(File.join(@cache_dir, "#{@lang}wiki-#{date}-*", "dumpstatus.json")).filter_map do |path|
        snap_date = File.basename(File.dirname(path))[/-(\d{8})-\h{12}\z/, 1]
        next unless snap_date

        snap = DumpSnapshot.parse(@lang, snap_date, File.read(path))
        snap if File.dirname(path) == snap.dir(@cache_dir)
      rescue SnapshotError
        nil
      end
    end

    def status_path(snap)
      File.join(snap.dir(@cache_dir), "dumpstatus.json")
    end

    def save_snapshot(snap)
      path = status_path(snap)
      write_atomically(path, snap.status_json) unless File.exist?(path)
      snap
    end

    def check_record_path
      File.join(@cache_dir, "#{@lang}wiki-checked.json")
    end

    def read_check_record
      JSON.parse(File.read(check_record_path))
    rescue Errno::ENOENT, JSON::ParserError
      nil
    end

    def record_check(snap)
      write_atomically(check_record_path, JSON.generate(
        "checked_at" => Time.now.utc.iso8601, "date" => snap.date, "snapshot" => snap.id
      ))
    end

    def fetch_status(date)
      uri = URI("#{DUMP_BASE_URL}/#{@lang}wiki/#{date}/dumpstatus.json")
      response = Wp2txt.ssl_safe_get(uri)
      return response.body if response.is_a?(Net::HTTPSuccess)
      raise SnapshotError, "#{@lang}wiki #{date}: no dump status (#{response.code})" if response.is_a?(Net::HTTPNotFound)

      raise Wp2txt::NetworkError, "#{uri}: #{response.code} #{response.message}"
    end

    # Dump dates listed on the server, newest first
    def list_dump_dates
      uri = URI("#{DUMP_BASE_URL}/#{@lang}wiki/")
      response = Wp2txt.ssl_safe_get(uri)
      raise Wp2txt::NetworkError, "Failed to fetch dump list for #{@lang}wiki (#{response.code})" unless response.is_a?(Net::HTTPSuccess)

      dates = response.body.scan(%r{href="(\d{8})/"}).flatten.uniq.sort.reverse
      raise SnapshotError, "No dumps found for #{@lang}wiki" if dates.empty?

      dates
    end

    def index_url
      file_url(snapshot.index_file)
    end

    def multistream_url
      file_url(snapshot.dump_file)
    end

    def file_url(info)
      "#{DUMP_BASE_URL}/#{@lang}wiki/#{snapshot.date}/#{info.name}"
    end

    # --- checking cached files ------------------------------------------

    # The version's own name for one of its files: a hard link, in the
    # version's directory, to the very file that was checked against the
    # version. Readers use it, so whatever later happens to the cache's shared
    # name for the file (another version of the same date put there), they
    # keep reading what was checked. It exists only once the file has passed.
    def pinned_path(info)
      File.join(snapshot.dir(@cache_dir), info.name)
    end

    # Use a cached file once it matches the version, else fetch it. A cached
    # file that does not match is set aside, never overwritten, so a process
    # still reading it is not affected.
    # @return [String] the pinned path of the file
    def ensure_file(info, path, url, force:, label:)
      pinned = pinned_path(info)
      if !force && usable_pin?(info)
        puts "Using cached #{label}: #{File.basename(path)}"
        $stdout.flush
        return pinned
      end

      if File.exist?(path) && !force
        if File.exist?(download_meta_path(path))
          puts "Resuming the #{label} download: #{File.basename(path)}"
        elsif (checked = check_and_pin(info, path))
          puts "Using cached #{label}: #{File.basename(path)}"
          $stdout.flush
          return checked
        else
          set_aside(path)
        end
      end

      puts "Downloading #{label}: #{url}"
      $stdout.flush
      download_file(url, path, expected_size: info.size, sha1: info.sha1, pin_to: pinned)
      pinned
    end

    # Whether the version's pinned file is there and still of the version's
    # size; one that is not is set aside, to be checked or fetched again
    def usable_pin?(info)
      pinned = pinned_path(info)
      return false unless File.exist?(pinned) || File.symlink?(pinned)
      return true if File.file?(pinned) && !File.symlink?(pinned) && File.size(pinned) == info.size

      set_aside(pinned)
      false
    end

    # Whether path names the very file pinned for the version
    def pinned_file?(info, path)
      pinned = pinned_path(info)
      return false unless File.exist?(path) && File.exist?(pinned)

      a = File.stat(path)
      b = File.stat(pinned)
      a.ino == b.ino && a.dev == b.dev
    end

    # Make target another name of source, replacing whatever target named
    def link_atomically(source, target)
      tmp = "#{target}.#{Process.pid}.#{SecureRandom.hex(4)}.link"
      File.link(source, tmp)
      File.rename(tmp, target)
    rescue Errno::EPERM, Errno::EXDEV, Errno::ENOTSUP, Errno::EMLINK => e
      raise SnapshotError, "cannot keep #{File.basename(source)} for dump version #{snapshot.date}: the cache directory " \
                           "must allow hard links (#{e.message})"
    ensure
      FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
    end

    # Check the file at path against the version through one open
    # descriptor, and pin what was checked
    # @return [String, nil] the pinned path, or nil when the file does not match
    def check_and_pin(info, path)
      File.open(path, "rb") do |io|
        return nil unless io.stat.size == info.size

        puts "Checking #{File.basename(path)} (#{format_size(info.size)})..." if info.size >= PROGRESS_MIN_BYTES
        digest = Digest::SHA1.new
        while (chunk = io.read(4 * 1024 * 1024))
          digest << chunk
        end
        return nil unless digest.hexdigest == info.sha1

        pin(info, path, io.stat)
      end
    end

    # Link the version's name to the file at path, provided path still names
    # the file that was checked (stat taken from the checked descriptor)
    def pin(info, path, checked_stat)
      pinned = pinned_path(info)
      FileUtils.mkdir_p(File.dirname(pinned))
      tmp = "#{pinned}.#{Process.pid}.#{SecureRandom.hex(4)}.link"
      begin
        File.link(path, tmp)
      rescue Errno::EPERM, Errno::EXDEV, Errno::ENOTSUP, Errno::EMLINK => e
        raise SnapshotError, "cannot keep #{File.basename(path)} for dump version #{snapshot.date}: the cache directory " \
                             "must allow hard links (#{e.message})"
      end
      linked = File.stat(tmp)
      unless linked.ino == checked_stat.ino && linked.dev == checked_stat.dev
        raise SnapshotError, "#{File.basename(path)} changed while it was being checked"
      end

      File.rename(tmp, pinned)
      pinned
    ensure
      FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
    end

    def set_aside(path)
      target = "#{path}.bad-#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}"
      File.rename(path, target)
      warn "#{File.basename(path)} does not match dump version #{snapshot.date}; set aside as #{File.basename(target)}"
    end

    # --- fetching ---------------------------------------------------------

    # Contiguous ranges, merged into groups no larger than MAX_GROUP_BYTES
    def range_groups(ranges)
      ranges.each_with_object([]) do |(s, e), groups|
        last = groups.last
        if last && last.last[1] == s && e - last.first[0] <= MAX_GROUP_BYTES
          last << [s, e]
        else
          groups << [[s, e]]
        end
      end
    end

    def fetch_group(store, group, failures)
      start = group.first[0]
      finish = group.last[1]
      data = with_attempts { fetch_bytes(multistream_url, start, finish - 1) }
      group.each do |s, e|
        store.store(s, e, data.byteslice(s - start, e - s))
      rescue StreamError => e
        failures << [s, e.message]
      end
    rescue Wp2txt::NetworkError, *NETWORK_ERRORS => e
      group.each { |s, _| failures << [s, e.message] }
    end

    def with_attempts
      attempts = 0
      begin
        attempts += 1
        yield
      rescue TransientFetchError, *(NETWORK_ERRORS - [Wp2txt::NetworkError]) => e
        raise TransientFetchError, e.message if attempts >= FETCH_ATTEMPTS

        delay = 2**attempts
        warn "  Network error (attempt #{attempts}/#{FETCH_ATTEMPTS}): #{e.message}. Retrying in #{delay}s..."
        sleep delay
        retry
      end
    end

    def http_for(uri)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == "https")
      http.open_timeout = DEFAULT_HTTP_TIMEOUT
      http.read_timeout = DEFAULT_HTTP_TIMEOUT
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER if http.use_ssl?
      http
    end

    # Bytes first..last (inclusive) of a file of this version, checked against
    # the response's Content-Range and the size the version records
    def fetch_bytes(url, first, last)
      uri = URI(url)
      request = Net::HTTP::Get.new(uri)
      request["Range"] = "bytes=#{first}-#{last}"
      expected = last - first + 1
      data = +"".b
      http_for(uri).request(request) do |response|
        check_partial_response(response, first, last, snapshot.dump_file.size)
        check_validators(response)
        response.read_body do |chunk|
          data << chunk
          raise Wp2txt::NetworkError, "#{url}: more data than the #{expected} bytes asked for" if data.bytesize > expected
        end
      end
      raise TransientFetchError, "#{url}: #{data.bytesize} of #{expected} bytes received" if data.bytesize < expected

      data
    end

    def check_partial_response(response, first, last, total)
      code = response.code.to_i
      raise TransientFetchError, "#{response.code} #{response.message}" if code >= 500 || code == 429
      unless code == 206
        raise Wp2txt::NetworkError, "the server answered a range request with #{response.code}, not 206"
      end

      range = response["Content-Range"].to_s.match(%r{\Abytes (\d+)-(\d+)/(\d+|\*)\z})
      unless range && range[1].to_i == first && range[2].to_i == last && range[3] == total.to_s
        raise Wp2txt::NetworkError, "unexpected Content-Range #{response['Content-Range'].inspect} " \
                                    "for bytes #{first}-#{last} of #{total}"
      end
    end

    # The ETag and Last-Modified of the dump file are recorded with the version
    # at its first range and must match on every later one: ranges of a file
    # replaced on the server would decompress fine and still not belong together
    def check_validators(response)
      seen = { "etag" => response["ETag"], "last_modified" => response["Last-Modified"] }.compact
      return if seen.empty?

      FileUtils.mkdir_p(snapshot.dir(@cache_dir))
      File.open(File.join(snapshot.dir(@cache_dir), "validators.lock"), File::RDWR | File::CREAT, 0o644) do |lock|
        # One lock for threads and processes alike: each opens its own descriptor
        lock.flock(File::LOCK_EX)
        path = File.join(snapshot.dir(@cache_dir), "validators.json")
        recorded = begin
          JSON.parse(File.read(path))
        rescue Errno::ENOENT, JSON::ParserError
          {}
        end
        changed = seen.select { |key, value| recorded.key?(key) && recorded[key] != value }
        unless changed.empty?
          raise Wp2txt::NetworkError, "the dump file on the server is not the one fetched before " \
                                      "(#{changed.keys.join(', ')} changed); check for a newer version with --update-cache"
        end
        write_atomically(path, JSON.pretty_generate(recorded.merge(seen))) if (seen.keys - recorded.keys).any?
      end
    end

    # Download metadata file path for tracking resumable downloads
    def download_meta_path(path)
      "#{path}.wp2txt_download"
    end

    def part_path(path)
      "#{path}.part"
    end

    # Get remote file info via HEAD request
    # @return [Hash] { size:, etag:, last_modified: }
    def get_remote_file_info(url)
      uri = URI(url)
      response = http_for(uri).request(Net::HTTP::Head.new(uri))

      {
        size: response["Content-Length"]&.to_i || 0,
        etag: response["ETag"],
        last_modified: response["Last-Modified"],
        accept_ranges: response["Accept-Ranges"] == "bytes"
      }
    end

    # Save download metadata for resume support
    def save_download_meta(path, url, remote_info)
      meta = {
        url: url,
        size: remote_info[:size],
        etag: remote_info[:etag],
        last_modified: remote_info[:last_modified],
        started_at: Time.now.iso8601
      }
      File.write(download_meta_path(path), JSON.pretty_generate(meta))
    end

    # Load download metadata
    # @return [Hash, nil] Metadata or nil if not found/invalid
    def load_download_meta(path)
      meta_path = download_meta_path(path)
      return nil unless File.exist?(meta_path)

      JSON.parse(File.read(meta_path), symbolize_names: true)
    rescue JSON::ParserError
      nil
    end

    # Clean up download metadata
    def cleanup_download_meta(path)
      FileUtils.rm_f(download_meta_path(path))
    end

    # Check if resume is safe (server file hasn't changed)
    def can_resume_download?(path, url)
      return false unless File.exist?(part_path(path))

      meta = load_download_meta(path)
      return false unless meta && meta[:url] == url

      # Check if metadata is not too old (max 7 days)
      if meta[:started_at]
        started = Time.parse(meta[:started_at]) rescue nil
        if started && (Time.now - started) > Wp2txt.days_to_seconds(RESUME_METADATA_MAX_AGE_DAYS)
          puts "  Partial download is too old (>#{RESUME_METADATA_MAX_AGE_DAYS} days). Starting fresh."
          return false
        end
      end

      remote_info = get_remote_file_info(url)
      if meta[:etag] && remote_info[:etag]
        if meta[:etag] != remote_info[:etag]
          puts "  Server file has changed (ETag mismatch). Starting fresh."
          return false
        end
      elsif meta[:last_modified] && remote_info[:last_modified]
        if meta[:last_modified] != remote_info[:last_modified]
          puts "  Server file has changed (Last-Modified mismatch). Starting fresh."
          return false
        end
      end

      unless remote_info[:accept_ranges]
        puts "  Server doesn't support resume. Starting fresh."
        return false
      end

      true
    end

    # Download a whole file into <path>.part, resuming an interrupted
    # download of the same file, and put it in place only once it is complete
    # (and, when known, of the expected size and SHA-1). One process at a
    # time downloads a given file; the lock goes with the process.
    # @param pin_to [String, nil] also link the finished file under this name
    def download_file(url, path, expected_size: nil, sha1: nil, pin_to: nil)
      FileUtils.mkdir_p(File.dirname(path))
      File.open("#{path}.lock", File::RDWR | File::CREAT, 0o644) do |lock|
        unless lock.flock(File::LOCK_EX | File::LOCK_NB)
          raise Wp2txt::NetworkError, "another process is downloading #{File.basename(path)}"
        end

        adopt_legacy_partial(path)
        with_attempts { download_to_part(url, path, expected_size) }
        part = part_path(path)
        actual = File.size(part)
        raise Wp2txt::NetworkError, "#{File.basename(path)}: #{actual} bytes, expected #{expected_size}" \
          if expected_size && actual != expected_size
        if sha1 && Digest::SHA1.file(part).hexdigest != sha1
          FileUtils.rm_f(part)
          cleanup_download_meta(path)
          raise Wp2txt::NetworkError, "#{File.basename(path)} does not match the SHA-1 the dump status records"
        end

        if pin_to
          FileUtils.mkdir_p(File.dirname(pin_to))
          link_atomically(part, pin_to)
        end
        File.rename(part, path)
        cleanup_download_meta(path)
      end
      path
    end

    # Downloads interrupted before this version wrote straight to the final
    # path with a .wp2txt_download record; continue them as a part file
    def adopt_legacy_partial(path)
      return unless File.exist?(path) && File.exist?(download_meta_path(path)) && !File.exist?(part_path(path))

      File.rename(path, part_path(path))
    end

    def download_to_part(url, path, expected_size)
      uri = URI(url)
      part = part_path(path)
      offset = File.exist?(part) ? File.size(part) : 0
      resume = offset.positive? && can_resume_download?(path, url)
      # A part file longer than the whole file cannot be continued
      resume = false if resume && expected_size && offset > expected_size
      unless resume
        FileUtils.rm_f(part)
        offset = 0
        remote_info = get_remote_file_info(url)
        save_download_meta(path, url, remote_info) if remote_info[:size].positive?
      end
      total = expected_size || load_download_meta(path)&.dig(:size)
      return if resume && total && offset == total

      request = Net::HTTP::Get.new(uri)
      request["Range"] = "bytes=#{offset}-" if resume
      puts "  Resuming from #{format_size(offset)}" if resume
      File.open(part, resume ? "ab" : "wb") do |file|
        http_for(uri).request(request) do |response|
          if resume
            check_partial_response(response, offset, total - 1, total) if total
          else
            code = response.code.to_i
            raise TransientFetchError, "#{response.code} #{response.message}" if code >= 500 || code == 429
            raise Wp2txt::NetworkError, "Download failed: #{response.code} #{response.message}" unless code == 200
          end
          total ||= response["Content-Length"]&.to_i
          downloaded = offset
          response.read_body do |chunk|
            file.write(chunk)
            downloaded += chunk.bytesize
            raise Wp2txt::NetworkError, "#{url}: more data than the #{total} bytes expected" if total && downloaded > total

            show_progress(downloaded, total)
          end
          puts if total && total >= PROGRESS_MIN_BYTES
        end
      end
      written = File.size(part)
      raise TransientFetchError, "#{url}: #{written} of #{total} bytes received" if total && written < total
    end

    def show_progress(done, total)
      return unless total && total >= PROGRESS_MIN_BYTES

      print "\r  Progress: #{(done * 100.0 / total).round(1)}% (#{format_size(done)} / #{format_size(total)})"
      $stdout.flush
    end

    def write_atomically(path, content)
      FileUtils.mkdir_p(File.dirname(path))
      tmp = "#{path}.#{Process.pid}.#{SecureRandom.hex(4)}.part"
      File.write(tmp, content)
      File.rename(tmp, path)
    ensure
      FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
    end
  end

  # Lists the articles of a Wikipedia category (and of its subcategories down
  # to max_depth) through the MediaWiki API, as it is now, not as of a dump.
  #
  # Subcategories are followed by page ID, breadth first, each from the
  # shallowest depth it is reached at, so the result does not depend on the
  # order the API lists them in. A listing that cannot be read in full raises
  # IncompleteListing, which carries what was read; it is never passed off as
  # the whole category.
  class CategoryFetcher
    API_ENDPOINT = "https://%s.wikipedia.org/w/api.php"
    MAX_LIMIT = 500
    RATE_LIMIT_DELAY = 0.1

    # A category listing and how far it got
    # articles: title => page ID; categories: [{name:, id:, depth:, article_count:}]
    Listing = Struct.new(:articles, :categories, :complete, :error, :started_at, :finished_at, keyword_init: true)

    # Raised when the API cannot list a category in full
    class ListingError < Wp2txt::NetworkError; end

    # Raised when a listing stops part way; #listing holds what was read
    class IncompleteListing < Wp2txt::NetworkError
      attr_reader :listing

      def initialize(message, listing)
        super(message)
        @listing = listing
      end
    end

    # Raised when the category does not exist on the wiki
    class CategoryNotFound < Wp2txt::Error; end

    attr_reader :lang, :category, :max_depth

    def initialize(lang, category, max_depth: 0)
      @lang = lang.to_s
      @requested = category.to_s.strip
      @category = normalize_category_name(category)
      @max_depth = max_depth
    end

    # The listing, read once and kept for later calls
    # @return [Listing]
    # @raise [IncompleteListing, CategoryNotFound]
    def fetch_listing
      @listing ||= read_listing
      raise IncompleteListing.new("the listing of #{@category} could not be read in full: #{@listing.error}", @listing) \
        unless @listing.complete

      @listing
    end

    # Preview mode - returns statistics without full article list
    def fetch_preview
      preview_of(fetch_listing)
    end

    def preview_of(listing)
      {
        category: @category,
        depth: @max_depth,
        subcategories: listing.categories.map { |c| { name: c[:name], article_count: c[:article_count] } },
        total_subcategories: [listing.categories.size - 1, 0].max,
        total_articles: listing.articles.size
      }
    end

    # Fetch all article titles in the category (and subcategories if depth > 0)
    def fetch_articles
      fetch_listing.articles.keys
    end

    private

    def normalize_category_name(name)
      name.to_s.strip.sub(/\A[Cc]ategory:/, "").strip
    end

    def read_listing
      started_at = Time.now.utc
      articles = {}
      categories = []
      current = nil
      root = resolve_root
      raise CategoryNotFound, "category not found on #{@lang}.wikipedia.org: #{@requested}" unless root

      visited = Set[root[:id]]
      level = [root]
      depth = 0
      until level.empty?
        next_level = []
        level.each do |cat|
          current = cat
          count = 0
          list_members(cat[:id]) do |member|
            case member["ns"]
            when 0
              articles[member["title"]] ||= member["pageid"]
              count += 1
            when 14
              next_level << { id: member["pageid"], title: member["title"] } if depth < @max_depth && visited.add?(member["pageid"])
            end
          end
          categories << { name: display_name(cat[:title]), id: cat[:id], depth: depth, article_count: count }
        end
        level = next_level
        depth += 1
      end
      Listing.new(articles: articles, categories: categories, complete: true,
                  started_at: started_at, finished_at: Time.now.utc)
    rescue ListingError, *DumpManager::NETWORK_ERRORS => e
      raise if e.is_a?(IncompleteListing)

      where = current ? display_name(current[:title]) : @category
      @listing = Listing.new(articles: articles, categories: categories, complete: false,
                             error: "#{where}: #{e.message}", started_at: started_at, finished_at: Time.now.utc)
      raise IncompleteListing.new("the listing of #{where} could not be read in full: #{e.message}", @listing)
    end

    # The category as the wiki names it, with its page ID. A name given with
    # a namespace prefix (in any language) is tried as written first.
    def resolve_root
      candidates = []
      candidates << @requested if @requested.include?(":")
      candidates << "Category:#{@category}"
      candidates.uniq.each do |title|
        query = api_get(action: "query", titles: title)["query"]
        pages = query.is_a?(Hash) ? query["pages"] : nil
        raise ListingError, "unexpected response for #{title}" unless pages.is_a?(Array)

        page = pages.first
        return { id: page["pageid"], title: page["title"] } if page && page["ns"] == 14 && page["pageid"].is_a?(Integer)
      end
      nil
    end

    # Yield every member of a category, page by page through all continuation
    def list_members(page_id)
      continuation = {}
      seen = Set.new
      loop do
        response = api_get(action: "query", list: "categorymembers", cmpageid: page_id, cmtype: "page|subcat",
                           cmprop: "ids|title", cmlimit: MAX_LIMIT, **continuation)
        query = response["query"]
        list = query.is_a?(Hash) ? query["categorymembers"] : nil
        raise ListingError, "unexpected response for category #{page_id}" unless list.is_a?(Array)
        unless list.all? { |m| m.is_a?(Hash) && m["pageid"].is_a?(Integer) && m["ns"].is_a?(Integer) && m["title"].is_a?(String) }
          raise ListingError, "malformed members of category #{page_id}"
        end

        list.each { |member| yield member }
        following = response["continue"]
        break if following.nil?
        unless following.is_a?(Hash) && following.any? && following.all? { |k, v| k.is_a?(String) && v.is_a?(String) }
          raise ListingError, "malformed continuation for category #{page_id}"
        end
        raise ListingError, "the listing of category #{page_id} does not advance" unless seen.add?(following.to_a.sort)

        continuation = following.transform_keys(&:to_sym)
        sleep(RATE_LIMIT_DELAY)
      end
    end

    # GET the API; a failure is an error, never an empty result
    def api_get(params)
      uri = URI(format(API_ENDPOINT, @lang))
      uri.query = URI.encode_www_form(params.merge(format: "json", formatversion: 2))
      attempts = 0
      begin
        attempts += 1
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = true
        http.open_timeout = DEFAULT_HTTP_TIMEOUT
        http.read_timeout = DEFAULT_HTTP_TIMEOUT
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        response = http.request(Net::HTTP::Get.new(uri))
        code = response.code.to_i
        raise DumpManager::TransientFetchError, "#{response.code} #{response.message}" if code >= 500 || code == 429
        raise ListingError, "#{response.code} #{response.message}" unless response.is_a?(Net::HTTPSuccess)

        body = JSON.parse(response.body)
        raise ListingError, "unexpected response" unless body.is_a?(Hash)
        raise ListingError, body["error"].is_a?(Hash) ? body["error"]["info"].to_s : body["error"].to_s if body.key?("error")

        body
      rescue DumpManager::TransientFetchError, Net::OpenTimeout, Net::ReadTimeout, SocketError, Errno::ECONNRESET,
             Errno::ECONNREFUSED, Errno::EHOSTUNREACH, OpenSSL::SSL::SSLError => e
        if attempts <= MAX_HTTP_RETRIES
          delay = 2**attempts
          warn "  API request failed (attempt #{attempts}/#{MAX_HTTP_RETRIES + 1}): #{e.message}. Retrying in #{delay}s..."
          sleep delay
          retry
        end
        raise ListingError, e.message
      rescue JSON::ParserError => e
        raise ListingError, "invalid JSON: #{e.message}"
      end
    end

    # A category title without its namespace prefix, for display
    def display_name(title)
      title.to_s.split(":", 2).last
    end
  end
end
