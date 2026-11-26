# frozen_string_literal: true

require "sqlite3"
require "fileutils"
require "digest"
require "securerandom"
require_relative "bz2_stream"

module Wp2txt
  # SQLite-based cache for multistream index
  # Dramatically speeds up repeated index access by storing parsed entries in SQLite
  #
  # A cache file is built under a temporary name, line by line from the index
  # (never holding the whole index in memory), and put in place by rename only
  # once complete. A published cache is never written to again; readers open
  # it read-only.
  class IndexCache
    CACHE_VERSION = 2
    CACHE_SUFFIX = ".sqlite3"
    BATCH_SIZE = 50_000

    attr_reader :cache_path, :source_path

    # @param identity [String, nil] SHA-1 of the index file, when known: the
    #   cache is then bound to that very file, not just to its path and size
    def initialize(source_path, cache_dir: nil, identity: nil)
      @source_path = source_path
      @cache_dir = cache_dir || default_cache_dir
      @identity = identity
      @cache_path = build_cache_path
      @db = nil
    end

    # Check if cache exists and is valid for the current source file
    # @return [Boolean] true if cache is usable
    def valid?
      return false unless File.exist?(@cache_path)
      return false unless File.exist?(@source_path)

      begin
        open_db
        meta = load_metadata
        return false unless meta

        # Check cache version
        return false if meta[:cache_version].to_i != CACHE_VERSION
        return false if @identity && meta[:source_sha1] != @identity

        # Check source file hasn't changed
        source_stat = File.stat(@source_path)
        return false if meta[:source_mtime].to_i != source_stat.mtime.to_i
        return false if meta[:source_size].to_i != source_stat.size

        true
      rescue SQLite3::Exception
        false
      ensure
        close_db
      end
    end

    # Load index entries from cache
    # @return [Hash] { entries_by_title: {}, entries_by_id: {}, stream_offsets: [] }
    def load
      return nil unless valid?

      entries_by_title = {}
      entries_by_id = {}
      stream_offsets = []

      open_db
      begin
        # Load all entries
        @db.execute("SELECT title, page_id, byte_offset FROM index_entries") do |row|
          title, page_id, offset = row
          entry = { offset: offset, page_id: page_id, title: title }
          entries_by_title[title] = entry
          entries_by_id[page_id] = entry
        end

        # Load stream offsets
        @db.execute("SELECT byte_offset FROM stream_offsets ORDER BY byte_offset") do |row|
          stream_offsets << row[0]
        end

        { entries_by_title: entries_by_title, entries_by_id: entries_by_id, stream_offsets: stream_offsets }
      ensure
        close_db
      end
    end

    # Build the cache from the index file it belongs to, reading it line by
    # line. A failing decompressor leaves no cache behind.
    # @yield [Integer] lines read so far, every BATCH_SIZE lines
    # @raise [StreamError] when the index cannot be read in full
    def build!(&progress)
      publish do |db|
        insert = db.prepare("INSERT OR REPLACE INTO index_entries (title, page_id, byte_offset) VALUES (?, ?, ?)")
        offsets = db.prepare("INSERT OR IGNORE INTO stream_offsets (byte_offset) VALUES (?)")
        count = 0
        last_offset = nil
        db.transaction
        Wp2txt.each_index_line(@source_path) do |offset, page_id, title|
          insert.execute([title, page_id, offset])
          offsets.execute([offset]) unless offset == last_offset
          last_offset = offset
          count += 1
          next unless (count % BATCH_SIZE).zero?

          db.commit
          db.transaction
          progress&.call(count)
        end
        db.commit
        insert.close
        offsets.close
        count
      end
    end

    # Save index entries to cache
    # @param entries_by_title [Hash] title => entry hash
    # @param stream_offsets [Array<Integer>] sorted stream offsets
    def save(entries_by_title, stream_offsets)
      publish do |db|
        db.transaction
        stmt = db.prepare("INSERT INTO index_entries (title, page_id, byte_offset) VALUES (?, ?, ?)")
        entries_by_title.each do |title, entry|
          stmt.execute([title, entry[:page_id], entry[:offset]])
        end
        stmt.close

        stmt = db.prepare("INSERT INTO stream_offsets (byte_offset) VALUES (?)")
        stream_offsets.each { |offset| stmt.execute([offset]) }
        stmt.close
        db.commit
        entries_by_title.size
      end
      true
    end

    # Find entries by titles (efficient batch lookup)
    # @param titles [Array<String>] titles to look up
    # @return [Hash] title => entry or nil
    def find_by_titles(titles)
      return {} if titles.empty?
      return {} unless valid?

      results = {}
      open_db
      begin
        # Use IN clause with placeholders for batch lookup
        placeholders = titles.map { "?" }.join(",")
        sql = "SELECT title, page_id, byte_offset FROM index_entries WHERE title IN (#{placeholders})"

        # SQLite3 2.x requires bind variables as an array
        @db.execute(sql, titles) do |row|
          title, page_id, offset = row
          results[title] = { offset: offset, page_id: page_id, title: title }
        end

        results
      ensure
        close_db
      end
    end

    # Find entries by page IDs
    # @param page_ids [Array<Integer>] page IDs to look up
    # @return [Hash] page_id => entry, for the IDs found
    def find_by_ids(page_ids)
      return {} if page_ids.empty?
      return {} unless valid?

      results = {}
      open_db
      begin
        sql = "SELECT title, page_id, byte_offset FROM index_entries WHERE page_id IN (#{page_ids.map { '?' }.join(',')})"
        @db.execute(sql, page_ids) do |title, page_id, offset|
          results[page_id] = { offset: offset, page_id: page_id, title: title }
        end
        results
      ensure
        close_db
      end
    end

    # All stream offsets in ascending order (for lazy title lookup without
    # loading the full index into memory)
    # @return [Array<Integer>] sorted byte offsets
    def stream_offsets
      return [] unless valid?

      open_db
      begin
        @db.execute("SELECT byte_offset FROM stream_offsets ORDER BY byte_offset").map { |row| row[0] }
      ensure
        close_db
      end
    end

    # Get cache statistics
    def stats
      return nil unless File.exist?(@cache_path)

      open_db
      begin
        meta = load_metadata
        entry_count = @db.get_first_value("SELECT COUNT(*) FROM index_entries")
        stream_count = @db.get_first_value("SELECT COUNT(*) FROM stream_offsets")

        {
          cache_path: @cache_path,
          cache_size: File.size(@cache_path),
          entry_count: entry_count,
          stream_count: stream_count,
          source_path: meta[:source_path],
          source_mtime: meta[:source_mtime] ? Time.at(meta[:source_mtime].to_i) : nil,
          cache_version: meta[:cache_version]
        }
      ensure
        close_db
      end
    end

    # Delete cache file
    def clear!
      FileUtils.rm_f(@cache_path)
    end

    private

    def default_cache_dir
      File.expand_path("~/.wp2txt/cache")
    end

    def build_cache_path
      # Use source file basename + hash of full path for uniqueness; the
      # version is part of the name, so a cache of another layout is never
      # opened, let alone overwritten
      basename = File.basename(@source_path, ".*").sub(/-index$/, "")
      path_hash = Digest::MD5.hexdigest(@source_path)[0, 8]
      bound = @identity ? "_#{@identity[0, 12]}" : ""
      File.join(@cache_dir, "#{basename}_#{path_hash}#{bound}_v#{CACHE_VERSION}#{CACHE_SUFFIX}")
    end

    # Fill a new database under a temporary name, then put it in place.
    # The journal is a plain rollback journal, so the finished file stands on
    # its own (no -wal or -shm file to move with it).
    def publish
      FileUtils.mkdir_p(File.dirname(@cache_path))
      tmp = "#{@cache_path}.#{Process.pid}.#{SecureRandom.hex(4)}.building"
      db = SQLite3::Database.new(tmp)
      db.execute("PRAGMA journal_mode = DELETE")
      db.execute("PRAGMA synchronous = OFF")
      create_schema(db)
      source_stat = File.stat(@source_path)
      count = yield db
      save_metadata(db,
                    source_path: @source_path,
                    source_mtime: source_stat.mtime.to_i,
                    source_size: source_stat.size,
                    cache_version: CACHE_VERSION,
                    source_sha1: @identity,
                    entry_count: count)
      db.close
      db = nil
      File.rename(tmp, @cache_path)
      count
    ensure
      db&.close
      FileUtils.rm_f(Dir.glob("#{tmp}*")) if tmp
    end

    def open_db
      @db ||= SQLite3::Database.new(@cache_path, readonly: true)
      # Wait out transient SQLITE_BUSY from concurrent readers (e.g., parallel
      # extraction workers opening the cache simultaneously) instead of failing
      @db.busy_timeout = 5000
      @db.execute("PRAGMA cache_size = -64000") # 64MB cache
    end

    def close_db
      @db&.close
      @db = nil
    end

    def create_schema(db)
      db.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS metadata (
          key TEXT PRIMARY KEY,
          value TEXT
        )
      SQL

      db.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS index_entries (
          title TEXT PRIMARY KEY,
          page_id INTEGER,
          byte_offset INTEGER
        )
      SQL

      db.execute("CREATE INDEX IF NOT EXISTS idx_page_id ON index_entries(page_id)")
      db.execute("CREATE INDEX IF NOT EXISTS idx_byte_offset ON index_entries(byte_offset)")

      db.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS stream_offsets (
          byte_offset INTEGER PRIMARY KEY
        )
      SQL
    end

    def save_metadata(db, hash)
      stmt = db.prepare("INSERT OR REPLACE INTO metadata (key, value) VALUES (?, ?)")
      hash.each do |key, value|
        stmt.execute([key.to_s, value.to_s])
      end
      stmt.close
    end

    def load_metadata
      result = {}
      @db.execute("SELECT key, value FROM metadata") do |row|
        key, value = row
        result[key.to_sym] = value
      end
      result
    rescue SQLite3::Exception
      nil
    end
  end

  # Title lookups served from a built IndexCache, without loading the index
  # into memory (millions of entries for a large wiki). Offers the lookup
  # interface of MultistreamIndex that the reader and the extractor use.
  class LazyTitleIndex
    def initialize(index_cache)
      @cache = index_cache
    end

    def find_by_title(title)
      find_by_titles([title])[title]
    end

    # @return [Hash] title => entry, for the titles found
    def find_by_titles(titles)
      titles.each_slice(500).each_with_object({}) { |slice, found| found.merge!(@cache.find_by_titles(slice)) }
    end

    # @return [Hash] page_id => entry, for the IDs found
    def find_by_ids(page_ids)
      page_ids.each_slice(500).each_with_object({}) { |slice, found| found.merge!(@cache.find_by_ids(slice)) }
    end

    def stream_offset_for(title)
      find_by_title(title)&.fetch(:offset, nil)
    end

    def stream_offsets
      @stream_offsets ||= @cache.stream_offsets
    end
  end
end
