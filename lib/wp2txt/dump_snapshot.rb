# frozen_string_literal: true

require "digest"
require "json"
require_relative "constants"

module Wp2txt
  # Raised when a dump version cannot be used: its status is missing,
  # unfinished or malformed, or a file does not match what it records.
  class SnapshotError < Error; end

  # One finished version of a wiki's multistream dump, as Wikimedia's
  # dumpstatus.json describes it: the index and the dump file with their
  # sizes and SHA-1 digests. The snapshot ID is derived from those, so a file
  # replaced under the same date makes a different snapshot.
  class DumpSnapshot
    JOB = "articlesmultistreamdumprecombine"
    SHA1_FORMAT = /\A\h{40}\z/

    # name: file name on the dump server, size: bytes, sha1: hex digest
    FileInfo = Struct.new(:name, :size, :sha1, keyword_init: true)

    attr_reader :lang, :date, :index_file, :dump_file, :id, :status_json

    # @param lang [String, Symbol] wiki language code
    # @param date [String] dump date (YYYYMMDD)
    # @param status_json [String] the dumpstatus.json of that date
    # @raise [SnapshotError] when the multistream files are not finished or not fully described
    def self.parse(lang, date, status_json)
      status = JSON.parse(status_json)
      job = status.is_a?(Hash) ? status.dig("jobs", JOB) : nil
      raise SnapshotError, "#{lang}wiki #{date}: the multistream dump is not listed" unless job.is_a?(Hash)
      raise SnapshotError, "#{lang}wiki #{date}: the multistream dump is #{job['status'] || 'unfinished'}" unless job["status"] == "done"

      files = job["files"].is_a?(Hash) ? job["files"] : {}
      prefix = "#{lang}wiki-#{date}-pages-articles-multistream"
      new(lang, date,
          index_file: file_info(files, "#{prefix}-index.txt.bz2", lang, date),
          dump_file: file_info(files, "#{prefix}.xml.bz2", lang, date),
          status_json: status_json)
    rescue JSON::ParserError => e
      raise SnapshotError, "#{lang}wiki #{date}: unreadable dump status (#{e.message})"
    end

    def self.file_info(files, name, lang, date)
      entry = files[name]
      size = entry.is_a?(Hash) ? entry["size"] : nil
      sha1 = entry.is_a?(Hash) ? entry["sha1"] : nil
      unless size.is_a?(Integer) && size.positive? && sha1.is_a?(String) && sha1.match?(SHA1_FORMAT)
        raise SnapshotError, "#{lang}wiki #{date}: the dump status does not describe #{name}"
      end

      FileInfo.new(name: name, size: size, sha1: sha1.downcase)
    end
    private_class_method :file_info

    def initialize(lang, date, index_file:, dump_file:, status_json:)
      @lang = lang.to_s
      @date = date.to_s
      @index_file = index_file
      @dump_file = dump_file
      @status_json = status_json
      @id = Digest::SHA256.hexdigest([index_file, dump_file].map { |f| [f.name, f.size, f.sha1].join("\t") }.join("\n"))
    end

    def short_id
      @id[0, 12]
    end

    # Directory holding this snapshot's status, verification records and streams
    def dir(cache_dir)
      File.join(cache_dir, "#{@lang}wiki-#{@date}-#{short_id}")
    end

    def to_h
      { lang: @lang, date: @date, snapshot: @id }
    end

    # The dump's date as the moment templates count from (midnight UTC)
    def time
      DumpSnapshot.time_of(@date)
    end

    # @param date [String] YYYYMMDD
    # @return [Time, nil]
    def self.time_of(date)
      m = date.to_s.match(/\A(\d{4})(\d{2})(\d{2})\z/)
      m ? Time.utc(m[1].to_i, m[2].to_i, m[3].to_i) : nil
    end

    # The wiki language and dump date a Wikimedia dump file's name gives
    # ("jawiki-20261101-pages-articles-multistream.xml.bz2" => ["ja", "20261101"])
    # @return [Array(String, String), nil]
    def self.name_info(path)
      m = File.basename(path.to_s).match(/\A([a-z][a-z_-]*?)wiki-(\d{8})-/)
      m && [m[1].tr("_", "-"), m[2]]
    end
  end
end
