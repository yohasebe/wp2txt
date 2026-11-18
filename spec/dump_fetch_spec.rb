# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "webmock/rspec"
require_relative "support/multistream_fixture"
require_relative "support/dump_status"
require "wp2txt/multistream"

# Fetching from a dump server that serves the synthetic fixture dump
RSpec.describe "fetching dump versions and ranges" do
  include MultistreamFixture
  include DumpStatusFixture

  BASE = "https://dumps.wikimedia.org/testwiki"
  DATE = "20260101"

  around do |example|
    Dir.mktmpdir("wp2txt-fetch-") do |dir|
      @dir = dir
      WebMock.enable!
      WebMock.disable_net_connect!
      example.run
    ensure
      WebMock.reset!
      WebMock.allow_net_connect!
    end
  end

  let(:source_dir) { File.join(@dir, "source").tap { |d| FileUtils.mkdir_p(d) } }
  let(:cache_dir) { File.join(@dir, "cache") }
  let(:fixture) { create_fixture(source_dir) }
  let(:dump_bytes) { File.binread(fixture[0]) }
  let(:index_bytes) { bzip2(File.read(fixture[1])).b }
  let(:prefix) { "testwiki-#{DATE}-pages-articles-multistream" }
  let(:dump_url) { "#{BASE}/#{DATE}/#{prefix}.xml.bz2" }
  let(:index_url) { "#{BASE}/#{DATE}/#{prefix}-index.txt.bz2" }

  def serve_listing(*dates)
    stub_request(:get, "#{BASE}/").to_return(body: dates.map { |d| %(<a href="#{d}/">#{d}/</a>) }.join("\n"))
  end

  def serve_status(date, status: "done")
    stub_request(:get, "#{BASE}/#{date}/dumpstatus.json")
      .to_return(body: dump_status_json("test", date, index: index_bytes, dump: dump_bytes, status: status))
  end

  def serve_index
    stub_request(:head, index_url).to_return(headers: { "Content-Length" => index_bytes.bytesize.to_s,
                                                        "Accept-Ranges" => "bytes" })
    stub_request(:get, index_url).to_return(body: index_bytes)
  end

  # Serve byte ranges of the dump; the block may alter each response
  def serve_ranges(&alter)
    stub_request(:get, dump_url).to_return do |request|
      first, last = request.headers["Range"].to_s.match(/bytes=(\d+)-(\d+)/).captures.map(&:to_i)
      response = { status: 206, body: dump_bytes.byteslice(first..last),
                   headers: { "Content-Range" => "bytes #{first}-#{last}/#{dump_bytes.bytesize}" } }
      alter ? alter.call(response, first, last) : response
    end
  end

  def manager(**opts)
    Wp2txt::DumpManager.new(:test, cache_dir: cache_dir, **opts).tap { |m| allow(m).to receive(:sleep) }
  end

  def serve_version
    serve_listing(DATE)
    serve_status(DATE)
    serve_index
  end

  def extract(mgr, titles)
    index = Wp2txt::MultistreamIndex.new(mgr.download_index, use_cache: false, show_progress: false)
    entries = titles.map { |t| index.find_by_title(t) }
    offsets = index.stream_offsets
    ranges = entries.map { |e| [e[:offset], offsets[offsets.index(e[:offset]) + 1] || mgr.snapshot.dump_file.size] }
    reader = Wp2txt::MultistreamReader.new(mgr.fetch_streams(ranges), index)
    reader.each_entry_result(entries).to_h { |e, page, error| [e[:title], page ? page[:text] : error[:reason]] }
  end

  describe "choosing the dump version" do
    it "uses the newest finished version and skips one still in progress" do
      serve_listing("20260201", DATE)
      serve_status("20260201", status: "in-progress")
      serve_status(DATE)
      expect(manager.snapshot.date).to eq(DATE)
    end

    it "refuses a requested date whose dump is not finished" do
      serve_status(DATE, status: "in-progress")
      expect { manager(dump_date: DATE).snapshot }.to raise_error(Wp2txt::SnapshotError, /in-progress/)
    end

    it "uses the version checked recently without asking the server again" do
      serve_listing(DATE)
      serve_status(DATE)
      first = manager.snapshot
      WebMock.reset!
      expect(manager.snapshot.id).to eq(first.id)
    end

    it "asks the server again with update, even after a recent check" do
      serve_listing(DATE)
      serve_status(DATE)
      manager.snapshot
      manager(update: true).snapshot
      expect(a_request(:get, "#{BASE}/")).to have_been_made.twice
    end

    it "falls back to the newest cached version when the server cannot be reached" do
      serve_listing(DATE)
      serve_status(DATE)
      cached = manager(dump_expiry_days: 0).snapshot
      WebMock.reset!
      stub_request(:get, "#{BASE}/").to_raise(SocketError.new("offline"))
      fallback = manager(dump_expiry_days: 0)
      expect { fallback.snapshot }.to output(/using the cached dump of #{DATE}/).to_stderr
      expect(fallback.snapshot.id).to eq(cached.id)
    end

    it "uses a cached version of a requested date offline" do
      serve_listing(DATE)
      serve_status(DATE)
      manager.snapshot
      WebMock.reset!
      expect(manager(dump_date: DATE).snapshot.date).to eq(DATE)
    end
  end

  describe "the index file" do
    it "is checked against the version's SHA-1 and replaced, not reused, when it differs" do
      serve_version
      FileUtils.mkdir_p(cache_dir)
      stale = File.join(cache_dir, "testwiki-#{DATE}-multistream-index.txt.bz2")
      File.binwrite(stale, "x" * index_bytes.bytesize)

      mgr = manager
      expect { mgr.download_index }.to output(/set aside/).to_stderr.and output(/Downloading index/).to_stdout
      expect(File.binread(stale)).to eq(index_bytes)
      expect(Dir.children(cache_dir)).to include(a_string_matching(/index\.txt\.bz2\.bad-/))
      expect { manager.download_index }.to output(/Using cached index/).to_stdout
    end

    it "keeps giving the checked file when another file of the same size and time takes its name" do
      serve_version
      mgr = manager
      pinned = nil
      expect { pinned = mgr.download_index }.to output.to_stdout
      path = mgr.cached_index_path
      stat = File.stat(path)
      replacement = "#{path}.new"
      File.binwrite(replacement, "z" * stat.size)
      File.utime(stat.atime, stat.mtime, replacement)
      File.rename(replacement, path)
      again = nil
      expect { again = manager.download_index }.to output(/Using cached index/).to_stdout
      expect(again).to eq(pinned)
      expect(File.binread(again)).to eq(index_bytes)
    end

    it "is not pinned when another file takes its name while it is being checked" do
      serve_version
      FileUtils.mkdir_p(cache_dir)
      path = File.join(cache_dir, "testwiki-#{DATE}-multistream-index.txt.bz2")
      File.binwrite(path, index_bytes)
      other = "#{path}.other"
      File.binwrite(other, index_bytes)
      allow(File).to receive(:link).and_wrap_original do |original, source, target|
        File.rename(other, source)
        original.call(source, target)
      end
      expect { manager.download_index }.to raise_error(Wp2txt::SnapshotError, /changed while/)
    end

    it "is not used when the cache cannot keep it for the version, whether cached or fetched" do
      serve_version
      allow(File).to receive(:link).and_raise(Errno::EXDEV)
      expect { manager.download_index }.to raise_error(Wp2txt::SnapshotError, /hard links/).and output.to_stdout
      FileUtils.mkdir_p(cache_dir)
      File.binwrite(File.join(cache_dir, "testwiki-#{DATE}-multistream-index.txt.bz2"), index_bytes)
      expect { manager.download_index }.to raise_error(Wp2txt::SnapshotError, /hard links/)
    end

    it "is checked again when its kept file no longer has the version's size" do
      serve_version
      pinned = nil
      expect { pinned = manager.download_index }.to output.to_stdout
      File.truncate(pinned, 0)
      expect { manager.download_index }.to output(/set aside/).to_stderr.and output(/index/).to_stdout
      expect(File.binread(pinned)).to eq(index_bytes)
    end

    it "lets tools that read the shared name use it only while it names the version's file" do
      serve_version
      mgr = manager
      expect { mgr.download_index }.to output.to_stdout
      shared = mgr.cached_index_path
      File.binwrite("#{shared}.other", "another version")
      File.rename("#{shared}.other", shared)
      expect(mgr.mismatched_cached_files).to include(File.basename(shared))
      mgr.align_cached_names!
      expect(File.binread(shared)).to eq(index_bytes)
      expect(mgr.mismatched_cached_files).not_to include(File.basename(shared))
    end

    it "is not put in place when the download does not match the version" do
      serve_listing(DATE)
      serve_status(DATE)
      stub_request(:head, index_url).to_return(headers: { "Content-Length" => index_bytes.bytesize.to_s })
      stub_request(:get, index_url).to_return(body: "y" * index_bytes.bytesize)
      mgr = manager
      expect { mgr.download_index }.to raise_error(Wp2txt::NetworkError, /SHA-1/).and output.to_stdout
      expect(File.exist?(mgr.cached_index_path)).to be(false)
    end
  end

  describe "fetching ranges" do
    it "reads articles from the first and the last range without the rest of the dump" do
      serve_version
      serve_ranges
      result = nil
      expect { result = extract(manager, ["Film A", "Category:Films"]) }.to output(/Fetching 2 range/).to_stdout
      expect(result).to include("Film A" => a_string_including("Story here."), "Category:Films" => "Top category.\n")
    end

    it "keeps a fetched range for the next run" do
      serve_version
      serve_ranges
      expect { extract(manager, ["Film A"]) }.to output.to_stdout
      WebMock.reset!
      serve_version
      result = nil
      expect { result = extract(manager, ["Film A"]) }.to output(/\AUsing cached index[^\n]*\n\z/).to_stdout
      expect(result["Film A"]).to include("Story here.")
      expect(a_request(:get, dump_url)).not_to have_been_made
    end

    it "sets aside a damaged cached range and fetches it again" do
      serve_version
      serve_ranges
      expect { extract(manager, ["Film A"]) }.to output.to_stdout
      stored = Dir.glob(File.join(cache_dir, "*", "streams", "*.bz2")).first
      File.binwrite(stored, "\0" * File.size(stored))
      result = nil
      expect { result = extract(manager, ["Film A"]) }.to output(/Fetching 1 range/).to_stdout.and output(/damaged/).to_stderr
      expect(result["Film A"]).to include("Story here.")
      expect(Dir.glob(File.join(cache_dir, "*", "streams", "*.bad-*")).size).to eq(1)
    end

    it "refuses ranges of a file that changed on the server since an earlier range" do
      serve_version
      etag = '"one"'
      serve_ranges { |response, _first, _last| response.merge(headers: response[:headers].merge("ETag" => etag)) }
      expect { extract(manager, ["Film A"]) }.to output.to_stdout
      etag = '"two"'
      result = nil
      expect { result = extract(manager, ["Category:Films"]) }
        .to output.to_stdout.and output(/not the one fetched before/).to_stderr
      expect(result).to eq("Category:Films" => :stream_unavailable)
    end

    it "tries again after a short response" do
      serve_version
      calls = 0
      serve_ranges do |response, _first, _last|
        calls += 1
        calls == 1 ? response.merge(body: response[:body].byteslice(0, 10)) : response
      end
      result = nil
      expect { result = extract(manager, ["Film A"]) }.to output.to_stdout.and output(/attempt 1/).to_stderr
      expect(result["Film A"]).to include("Story here.")
    end

    {
      "a whole-file answer to a range request" => ->(r, _f, _l) { r.merge(status: 200) },
      "a Content-Range for other bytes" => ->(r, f, l) { r.merge(headers: { "Content-Range" => "bytes #{f + 1}-#{l + 1}/9" }) },
      "a Content-Range without the whole size" => ->(r, f, l) { r.merge(headers: { "Content-Range" => "bytes #{f}-#{l}/*" }) },
      "more bytes than asked for" => ->(r, _f, _l) { r.merge(body: "#{r[:body]}extra") },
      "data that does not decompress" => ->(r, _f, _l) { r.merge(body: "\0" * r[:body].bytesize) }
    }.each do |label, alter|
      it "leaves the range out, and its articles unavailable, after #{label}" do
        serve_version
        serve_ranges(&alter)
        result = nil
        expect { result = extract(manager, ["Film A"]) }.to output.to_stdout.and output(/Could not fetch/).to_stderr
        expect(result).to eq("Film A" => :stream_unavailable)
        expect(Dir.glob(File.join(cache_dir, "**", "*.bz2*")).grep(/streams/)).to be_empty
      end
    end
  end
end
