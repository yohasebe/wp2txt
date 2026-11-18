# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "support/multistream_fixture"
require "wp2txt/multistream"

RSpec.describe "building and reading the multistream index" do
  include MultistreamFixture

  around do |example|
    Dir.mktmpdir("wp2txt-index-") do |dir|
      @dir = dir
      example.run
    end
  end

  # The fixture's index, compressed as Wikimedia ships it
  def bz2_index
    _dump, index_path = create_fixture(@dir)
    path = "#{index_path}.bz2"
    File.binwrite(path, bzip2(File.read(index_path)))
    path
  end

  def offsets_of(path)
    Wp2txt.each_index_line(path).map { |offset, _id, _title| offset }.uniq
  end

  describe "Wp2txt.each_index_line" do
    it "refuses an index whose bzip2 data is cut short" do
      path = bz2_index
      File.binwrite(path, File.binread(path)[0...-20])
      expect { Wp2txt.each_index_line(path).to_a }.to raise_error(Wp2txt::StreamError, /incomplete or corrupt/)
    end

    it "lets the caller stop early without an error" do
      expect(Wp2txt.each_index_line(bz2_index).first(2).map { |_o, _i, title| title }).to eq(["Film A", "Film B"])
    end
  end

  describe Wp2txt::SiteInfo do
    it "is not valid when the text holds no siteinfo" do
      expect(Wp2txt::SiteInfo.parse("<mediawiki>")).not_to be_valid
      expect(Wp2txt::SiteInfo.parse(MultistreamFixture::FIXTURE_HEADER)).to be_valid
    end
  end

  describe Wp2txt::IndexCache do
    it "builds a read-only cache that answers lookups and lists every stream" do
      path = bz2_index
      cache = Wp2txt::IndexCache.new(path, cache_dir: @dir)
      expect(cache.build!).to eq(8)
      expect(cache).to be_valid
      lookup = Wp2txt::LazyTitleIndex.new(cache)
      expect(lookup.find_by_titles(["Film B", "Nowhere"]).keys).to eq(["Film B"])
      expect(lookup.find_by_title("Category:Films")).to include(page_id: 7)
      expect(lookup.stream_offsets).to eq(offsets_of(path))
      # Published as a single file, with no write-ahead log beside it
      expect(Dir.children(@dir).grep(/sqlite3/)).to eq([File.basename(cache.cache_path)])
    end

    it "leaves no cache behind when the index is cut short" do
      path = bz2_index
      File.binwrite(path, File.binread(path)[0...-20])
      cache = Wp2txt::IndexCache.new(path, cache_dir: @dir)
      expect { cache.build! }.to raise_error(Wp2txt::StreamError)
      expect(cache).not_to be_valid
      expect(Dir.children(@dir).grep(/sqlite3/)).to be_empty
    end

    it "is bound to the index it was built from when the index's digest is given" do
      path = bz2_index
      Wp2txt::IndexCache.new(path, cache_dir: @dir, identity: "a" * 40).build!
      expect(Wp2txt::IndexCache.new(path, cache_dir: @dir, identity: "a" * 40)).to be_valid
      expect(Wp2txt::IndexCache.new(path, cache_dir: @dir, identity: "b" * 40)).not_to be_valid
    end

    it "is rebuilt when its index changes" do
      path = bz2_index
      cache = Wp2txt::IndexCache.new(path, cache_dir: @dir)
      cache.build!
      File.utime(Time.now + 60, Time.now + 60, path)
      expect(cache).not_to be_valid
    end
  end

  describe Wp2txt::MultistreamIndex do
    it "keeps only the targets of a targeted scan and learns where their last stream ends" do
      path = bz2_index
      index = Wp2txt::MultistreamIndex.new(path, use_cache: false, target_titles: ["Film B"], show_progress: false)
      expect(index.entries_by_title.keys).to eq(["Film B"])
      expect(index).to be_early_terminated
      expect(index.stream_end_offset).to eq(offsets_of(path)[1])
    end

    it "reads a targeted scan to the end when a title is missing, still keeping only the targets" do
      index = Wp2txt::MultistreamIndex.new(bz2_index, use_cache: false, target_titles: ["Film B", "Nowhere"],
                                                      show_progress: false)
      expect(index.entries_by_title.keys).to eq(["Film B"])
      expect(index).not_to be_early_terminated
      expect(index.stream_offsets.size).to eq(2)
    end

    it "refuses an index cut short instead of reporting its later titles as missing" do
      path = bz2_index
      File.binwrite(path, File.binread(path)[0...-20])
      expect do
        Wp2txt::MultistreamIndex.new(path, use_cache: false, target_titles: ["Nowhere"], show_progress: false)
      end.to raise_error(Wp2txt::StreamError)
    end
  end
end
