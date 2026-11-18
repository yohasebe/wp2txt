# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "digest"
require_relative "bz2_stream"

module Wp2txt
  # Raised when a range of the dump is not in the stream store: it could not
  # be fetched. The articles it holds are unavailable, not cut short.
  class StreamUnavailableError < StreamError
    def reason
      :stream_unavailable
    end
  end

  # Index ranges of one dump snapshot, fetched one by one and kept as
  # separate files named by their byte range and the SHA-1 of their data. A
  # file is in place only once its data is complete and decompresses, so a
  # reader never sees a partial one; a file whose data no longer matches its
  # name is set aside and fetched again.
  class StreamStore
    # Hex digits of the SHA-1 kept in a stored file's name
    DIGEST_LENGTH = 16

    attr_reader :dir, :total_size

    # @param dir [String] directory of this snapshot's ranges
    # @param total_size [Integer] size of the whole dump file, where the last range ends
    def initialize(dir, total_size:)
      @dir = dir
      @total_size = total_size
    end

    # Stored file of a range, if any
    def path_for(offset, end_offset)
      Dir.glob(File.join(@dir, "#{offset}-#{end_offset}-*.bz2")).first
    end

    # Whether the range is stored intact. A stored file that does not match
    # its digest is set aside, so the range is fetched again.
    def have?(offset, end_offset)
      path = path_for(offset, end_offset)
      return false unless path
      return true if File.size(path) == end_offset - offset && Digest::SHA1.file(path).hexdigest.start_with?(digest_of(path))

      File.rename(path, "#{path}.bad-#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}")
      warn "  A cached range at offset #{offset} was damaged; fetching it again"
      false
    end

    # Compressed data of the range starting at offset
    # @param next_offset [Integer, nil] start of the next range; nil for the last range
    # @raise [StreamUnavailableError] when the range was not fetched
    def read_range(offset, next_offset)
      end_offset = next_offset || @total_size
      path = path_for(offset, end_offset)
      unless path && File.size(path) == end_offset - offset
        raise StreamUnavailableError.new("the range at offset #{offset} could not be fetched", offset: offset)
      end

      File.binread(path)
    end

    # Keep the data of a range once it decompresses in full
    # @raise [StreamError] when it does not
    def store(offset, end_offset, data)
      raise StreamError.new("range at offset #{offset} has #{data.bytesize} bytes, not #{end_offset - offset}", offset: offset) \
        unless data.bytesize == end_offset - offset

      Wp2txt.decompress_bz2(data, offset: offset)
      FileUtils.mkdir_p(@dir)
      path = File.join(@dir, "#{offset}-#{end_offset}-#{Digest::SHA1.hexdigest(data)[0, DIGEST_LENGTH]}.bz2")
      tmp = "#{path}.#{Process.pid}.#{SecureRandom.hex(4)}.part"
      File.binwrite(tmp, data)
      File.rename(tmp, path)
      path
    ensure
      FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
    end

    def digest_of(path)
      File.basename(path, ".bz2").split("-").last
    end

    # Bytes held, for the cache status
    def size
      Dir.glob(File.join(@dir, "*.bz2")).sum { |f| File.size(f) }
    end
  end
end
