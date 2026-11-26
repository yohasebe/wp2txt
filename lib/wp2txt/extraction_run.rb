# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "time"
require_relative "version"
require_relative "constants"
require_relative "template_patterns"

module Wp2txt
  # One run of a targeted extraction (--articles, --from-category): the result
  # for every requested title, the exit code that follows from them, and the
  # publication of the output files together with a manifest that lists them.
  #
  # Every requested title ends in exactly one state, so
  # requested = written + skipped_empty + failed always holds. An article is
  # written once however many requests come to it (a redirect and its target,
  # both in a category); the later requests record which one they share it with.
  class ExtractionRun
    EXIT_SUCCESS = 0
    EXIT_ERROR = 1
    EXIT_PARTIAL = 2

    REASONS = %i[not_found index_mismatch text_unavailable truncated stream_unavailable
                 redirect_unresolved identity_mismatch].freeze

    MANIFEST_SUFFIX = ".manifest.json"
    # Left in place of the previous manifest while its files are replaced; a
    # run that stops part way leaves this instead of a manifest
    PREVIOUS_SUFFIX = ".manifest.previous.json"

    attr_reader :run_id, :base_name, :staging_dir, :results

    # @param titles [Array<String>] requested titles, without duplicates
    # @param output_dir [String] where the output files and the manifest go
    # @param base_name [String] base name of the output files
    # @param source [Hash] what the articles were read from (lang, dump date, file)
    def initialize(titles, output_dir:, base_name:, source: {})
      @run_id = "#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}-#{SecureRandom.hex(4)}"
      @output_dir = File.expand_path(output_dir)
      @base_name = base_name
      @source = source
      @started_at = Time.now.utc
      @results = titles.to_h { |t| [t, { requested_title: t, status: :pending }] }
      @written_pages = {}
      @listing = nil
      @staging_dir = File.join(@output_dir, ".wp2txt-#{@run_id}")
      # The manifest in place when this run started: a failing run sets aside
      # only that one, never one a later run has published since
      @prior_run_id = read_record(manifest_path)&.dig("run_id") rescue nil
    end

    # Record that the list of titles came from a listing (a category), and
    # whether that listing was read in full
    def listing!(complete:, **details)
      @listing = { complete: complete }.merge(details)
    end

    # Add to what the articles were read from, once it is known
    def source!(**details)
      @source.merge!(details)
    end

    def located(title, as: title)
      @results.fetch(title)[:title] = as
    end

    # @param page_id [Integer, nil] the page written for it
    def written(title, page_id: nil)
      @written_pages[page_id] ||= title if page_id
      finish(title, :written)
    end

    # A request answered by an article already written for another request
    def written_as(title, earlier)
      finish(title, :written, same_as: earlier)
    end

    # The request an article was written for, if it was
    def written_for(page_id)
      @written_pages[page_id]
    end

    def skipped_empty(title)
      finish(title, :skipped_empty)
    end

    def failed(title, reason, detail = nil)
      raise ArgumentError, "unknown failure reason: #{reason}" unless REASONS.include?(reason)

      finish(title, :failed, reason: reason, detail: detail)
    end

    def counts
      states = @results.values.map { |r| r[:status] }
      written = states.count(:written)
      skipped = states.count(:skipped_empty)
      {
        requested: @results.size,
        located: @results.values.count { |r| r[:title] },
        retrieved: written + skipped,
        written: written,
        records: @results.values.count { |r| r[:status] == :written && !r[:same_as] },
        skipped_empty: skipped,
        failed: states.count(:failed)
      }
    end

    def failures
      @results.values.select { |r| r[:status] == :failed }
    end

    def listing_complete?
      @listing.nil? || @listing[:complete]
    end

    # Requested titles that have no result yet
    def pending
      @results.values.select { |r| r[:status] == :pending }
    end

    # Exit code for the run once its output is published
    # @param published [Boolean] whether the output and manifest were written
    def exit_code(published: true)
      return EXIT_ERROR unless published && pending.empty?

      c = counts
      return EXIT_SUCCESS if c[:failed].zero? && listing_complete?

      c[:written].positive? ? EXIT_PARTIAL : EXIT_ERROR
    end

    def manifest_path
      File.join(@output_dir, "#{@base_name}#{MANIFEST_SUFFIX}")
    end

    # Move the staged output files into the output directory, replace the
    # files of the previous run of the same base name, and publish the
    # manifest last. Runs writing to the same output directory take turns.
    # @param staged_files [Array<String>] files written under staging_dir
    # @return [Array<String>] paths of the published output files
    def publish!(staged_files)
      raise Wp2txt::Error, "#{pending.size} requested title(s) have no result" unless pending.empty?

      names = staged_files.map do |staged|
        name = File.basename(staged)
        unless File.dirname(File.expand_path(staged)) == @staging_dir && File.file?(staged) && !File.symlink?(staged) &&
           own_output_name?(name)
          raise ArgumentError, "not an output file of this run: #{staged}"
        end

        name
      end
      with_output_lock do
        previous_files = set_aside_previous_manifest(names)
        names.each { |name| File.rename(File.join(@staging_dir, name), File.join(@output_dir, name)) }
        (previous_files - names).each { |name| remove_previous_output(name) }
        write_manifest(names)
        FileUtils.rm_f(previous_manifest_path)
      end
      names.map { |name| File.join(@output_dir, name) }
    ensure
      discard_staging
    end

    # End a run that could not produce its output: drop what it staged and set
    # the previous manifest aside, so no manifest claims a result for this base
    def abandon!
      with_output_lock do
        current = read_record(manifest_path)
        set_aside_previous_manifest([]) if current && current["run_id"] == @prior_run_id
      end
    ensure
      discard_staging
    end

    def discard_staging
      FileUtils.rm_rf(@staging_dir) if File.directory?(@staging_dir)
    end

    def manifest(output_files)
      c = counts
      {
        "run_id" => @run_id,
        "wp2txt_version" => Wp2txt::VERSION,
        # The rules of rendering come with the version; the learned patterns with their data
        "template_patterns" => TemplatePatterns.digest,
        "started_at" => @started_at.iso8601,
        "finished_at" => Time.now.utc.iso8601,
        "exit_code" => exit_code,
        "source" => @source.transform_keys(&:to_s),
        "listing" => @listing&.transform_keys(&:to_s),
        "counts" => c.transform_keys(&:to_s),
        "requests" => @results.values.map { |r| r.compact.transform_keys(&:to_s).transform_values { |v| v.is_a?(Symbol) ? v.to_s : v } },
        "output_files" => output_files
      }.compact
    end

    private

    def finish(title, status, **extra)
      result = @results.fetch(title)
      raise ArgumentError, "#{title} already ended as #{result[:status]}" unless result[:status] == :pending

      result.merge!(status: status, **extra.compact)
    end

    def previous_manifest_path
      File.join(@output_dir, "#{@base_name}#{PREVIOUS_SUFFIX}")
    end

    def with_output_lock
      FileUtils.mkdir_p(@output_dir)
      File.open(@output_dir) do |dir|
        dir.flock(File::LOCK_EX)
        yield
      end
    end

    # The names OutputWriter gives this base: <base>.<ext> or <base>-<n>.<ext>
    def own_output_name?(name)
      name.match?(/\A#{Regexp.escape(@base_name)}(?:-\d+)?\.(?:txt|jsonl)\z/)
    end

    # Keep the earlier record as <base>.manifest.previous.json, listing the
    # files this run is about to publish as well, and remove the manifest. A
    # run that stops part way then leaves no manifest, and a record of every
    # file that may be in place for the next run to replace.
    # @return [Array<String>] output file names of earlier runs
    def set_aside_previous_manifest(new_names)
      records = [previous_manifest_path, manifest_path].filter_map { |path| read_record(path) }
      files = records.flat_map { |r| r["output_files"] }.uniq
      record = (records.last || {}).merge("output_files" => (files + new_names).uniq, "interrupted_run" => @run_id)
      write_json(previous_manifest_path, record)
      FileUtils.rm_f(manifest_path)
      files
    end

    # @return [Hash, nil] a manifest, nil when there is none
    # @raise [Wp2txt::FileIOError] when it cannot be read as one
    def read_record(path)
      return nil unless File.file?(path)

      record = JSON.parse(File.read(path))
      files = record.is_a?(Hash) ? record["output_files"] : nil
      return record if files.is_a?(Array) && files.all?(String)

      raise Wp2txt::FileIOError, "#{path} is not a manifest of wp2txt; move it away to continue"
    rescue JSON::ParserError
      raise Wp2txt::FileIOError, "#{path} is not a manifest of wp2txt; move it away to continue"
    end

    # Only plain files directly in the output directory, named as this base's output
    def remove_previous_output(name)
      return unless own_output_name?(name)

      path = File.join(@output_dir, name)
      File.unlink(path) if File.file?(path) && !File.symlink?(path)
    end

    def write_json(path, data)
      tmp = File.join(@output_dir, ".#{File.basename(path)}.#{@run_id}")
      File.write(tmp, JSON.pretty_generate(data) + "\n")
      File.rename(tmp, path)
    end

    def write_manifest(output_files)
      write_json(manifest_path, manifest(output_files))
    end
  end
end
