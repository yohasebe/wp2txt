# frozen_string_literal: true

require "open3"
require_relative "constants"

module Wp2txt
  # Raised when a multistream range cannot be read in full: the decompressor
  # failed, or the pages it holds are not well-formed XML. Other ranges of the
  # same dump are unaffected.
  class StreamError < Error
    attr_reader :offset

    def initialize(message, offset: nil)
      super(message)
      @offset = offset
    end

    # Why the articles of the range were not extracted
    def reason
      :truncated
    end
  end

  # Decompress one or more concatenated bzip2 streams held in memory.
  # A failing decompressor raises instead of returning the output it produced
  # before the failure, which would be a silently shortened text.
  def self.decompress_bz2(data, offset: nil)
    stdout, stderr, status = Open3.capture3("bzcat", stdin_data: data, binmode: true)
    unless status.success?
      raise StreamError.new("bzip2 data is incomplete or corrupt (exit #{status.exitstatus}): #{stderr.strip}",
                            offset: offset)
    end

    stdout.force_encoding(Encoding::UTF_8)
  end

  # Read a multistream index, one "offset:page_id:title" line at a time,
  # from a plain or bzip2-compressed file. Leaving the block early (break)
  # is fine; reading to the end through a failing decompressor raises, so a
  # cut-short index is never taken for a complete one.
  # @yield [Integer, Integer, String] offset, page_id, title
  # @raise [StreamError] when the index cannot be read in full
  def self.each_index_line(path)
    return enum_for(:each_index_line, path) unless block_given?

    read = lambda do |io|
      io.each_line do |line|
        parts = line.chomp.split(":", 3)
        next if parts.size < 3

        yield parts[0].to_i, parts[1].to_i, parts[2].scrub("\uFFFD")
      end
    end

    unless path.end_with?(".bz2")
      File.open(path, "r:UTF-8") { |io| read.call(io) }
      return
    end

    IO.popen(["bzcat", path], "r:UTF-8", err: File::NULL) { |io| read.call(io) }
    raise StreamError, "the index #{File.basename(path)} is incomplete or corrupt" unless $?.success?
  end
end
