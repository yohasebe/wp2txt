# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require_relative "support/multistream_fixture"
require "wp2txt/extractor"
require "wp2txt/output_writer"
require "wp2txt/formatter"
require "wp2txt/article"
require "wp2txt/cli_ui"

RSpec.describe Wp2txt::ExtractionRun do
  include MultistreamFixture

  around do |example|
    Dir.mktmpdir("wp2txt-run-") do |dir|
      @dir = dir
      example.run
    end
  end

  def new_run(titles, base: "jawiki_articles")
    described_class.new(titles, output_dir: File.join(@dir, "out"), base_name: base, source: { lang: "ja" })
  end

  # Write one staged output file holding the given text
  def stage(run, name, text)
    FileUtils.mkdir_p(run.staging_dir)
    path = File.join(run.staging_dir, name)
    File.write(path, text)
    path
  end

  def manifest(run)
    JSON.parse(File.read(run.manifest_path))
  end

  describe "results and exit codes" do
    it "accounts for every requested title exactly once" do
      run = new_run(%w[A B C D])
      run.located("A")
      run.written("A")
      run.located("B")
      run.skipped_empty("B")
      run.failed("C", :not_found)
      run.located("D")
      run.failed("D", :truncated, "bzip2 data is incomplete")
      expect(run.counts).to eq(requested: 4, located: 3, retrieved: 2, written: 1, records: 1, skipped_empty: 1, failed: 2)
      expect { run.written("A") }.to raise_error(ArgumentError, /already ended/)
      expect { run.failed("A", :whatever) }.to raise_error(ArgumentError, /unknown failure reason/)
    end

    {
      "every title written" => [%i[written written], true, 0],
      "every title skipped on request" => [%i[skipped_empty skipped_empty], true, 0],
      "some titles failed, some written" => [%i[written failed], true, 2],
      "every title failed" => [%i[failed failed], true, 1],
      "an incomplete listing with output" => [%i[written written], false, 2],
      "an incomplete listing without output" => [%i[skipped_empty skipped_empty], false, 1]
    }.each do |label, (states, complete, code)|
      it "exits with #{code} for #{label}" do
        run = new_run(%w[A B])
        run.listing!(complete: complete)
        states.zip(%w[A B]).each do |state, title|
          state == :failed ? run.failed(title, :not_found) : run.public_send(state, title)
        end
        expect(run.exit_code).to eq(code)
      end
    end

    it "neither publishes nor succeeds while a requested title has no result" do
      run = new_run(%w[A B])
      run.written("A")
      expect(run.exit_code).to eq(1)
      expect { run.publish!([]) }.to raise_error(Wp2txt::Error, /1 requested title/)
      expect(File.exist?(run.manifest_path)).to be(false)
    end

    it "exits with 1 when the output could not be published" do
      run = new_run(%w[A])
      run.written("A")
      expect(run.exit_code(published: false)).to eq(1)
    end
  end

  describe "#publish!" do
    it "publishes the output files and then a manifest listing them" do
      run = new_run(%w[A B])
      run.written("A")
      run.failed("B", :not_found)
      published = run.publish!([stage(run, "jawiki_articles-1.txt", "A\n")])

      expect(published.map { |p| File.basename(p) }).to eq(["jawiki_articles-1.txt"])
      expect(File.read(published.first)).to eq("A\n")
      expect(File.directory?(run.staging_dir)).to be(false)
      m = manifest(run)
      expect(m).to include("run_id" => run.run_id, "exit_code" => 2, "output_files" => ["jawiki_articles-1.txt"])
      expect(m["counts"]).to include("requested" => 2, "written" => 1, "failed" => 1)
      expect(m["requests"]).to include({ "requested_title" => "B", "status" => "failed", "reason" => "not_found" })
    end

    it "replaces the files of the previous run of the same base and leaves other files alone" do
      first = new_run(%w[A])
      first.written("A")
      first.publish!([stage(first, "jawiki_articles-1.txt", "old 1\n"), stage(first, "jawiki_articles-2.txt", "old 2\n")])
      out = File.dirname(first.manifest_path)
      File.write(File.join(out, "jawiki_articles-notes.txt"), "mine\n")
      File.write(File.join(out, "other-1.txt"), "other base\n")

      second = new_run(%w[A])
      second.written("A")
      second.publish!([stage(second, "jawiki_articles-1.txt", "new 1\n")])

      expect(File.read(File.join(out, "jawiki_articles-1.txt"))).to eq("new 1\n")
      expect(File.exist?(File.join(out, "jawiki_articles-2.txt"))).to be(false)
      expect(File.read(File.join(out, "jawiki_articles-notes.txt"))).to eq("mine\n")
      expect(File.read(File.join(out, "other-1.txt"))).to eq("other base\n")
      expect(manifest(second)["run_id"]).to eq(second.run_id)
      expect(Dir.children(out)).not_to include(a_string_matching(/previous/))
    end

    it "leaves no manifest, only the previous one set aside, when publication stops part way" do
      first = new_run(%w[A])
      first.written("A")
      first.publish!([stage(first, "jawiki_articles-1.txt", "old\n")])

      second = new_run(%w[A])
      second.written("A")
      staged = stage(second, "jawiki_articles-1.txt", "new\n")
      allow(File).to receive(:rename).and_call_original
      allow(File).to receive(:rename).with(staged, anything).and_raise(Errno::ENOSPC)
      expect { second.publish!([staged]) }.to raise_error(Errno::ENOSPC)

      expect(File.exist?(second.manifest_path)).to be(false)
      previous = second.manifest_path.sub(".manifest.json", ".manifest.previous.json")
      expect(JSON.parse(File.read(previous))["run_id"]).to eq(first.run_id)
      expect(File.directory?(second.staging_dir)).to be(false)
    end

    it "lets the next run remove files a stopped run had already put in place" do
      first = new_run(%w[A])
      first.written("A")
      first.publish!([stage(first, "jawiki_articles-1.txt", "1\n")])

      stopped = new_run(%w[A])
      stopped.written("A")
      staged = [stage(stopped, "jawiki_articles-1.txt", "s1\n"), stage(stopped, "jawiki_articles-2.txt", "s2\n")]
      allow(stopped).to receive(:write_manifest).and_raise(Errno::ENOSPC)
      expect { stopped.publish!(staged) }.to raise_error(Errno::ENOSPC)
      out = File.dirname(first.manifest_path)
      expect(File.exist?(File.join(out, "jawiki_articles-2.txt"))).to be(true)

      last = new_run(%w[A])
      last.written("A")
      last.publish!([stage(last, "jawiki_articles-1.txt", "new\n")])
      expect(Dir.children(out).sort).to eq(%w[jawiki_articles-1.txt jawiki_articles.manifest.json])
    end

    it "removes only files named as this base's output, whatever the previous manifest lists" do
      out = File.join(@dir, "out")
      FileUtils.mkdir_p(out)
      kept = %w[jawiki_articles_other.manifest.json jawiki_articles-notes.txt jawiki_articles.txt.bak other.txt]
      kept.each { |name| File.write(File.join(out, name), "x") }
      File.write(File.join(out, "jawiki_articles.manifest.json"),
                 JSON.generate("output_files" => kept + ["../escape.txt", "jawiki_articles-3.jsonl"]))
      File.write(File.join(out, "jawiki_articles-3.jsonl"), "old")

      run = new_run(%w[A])
      run.written("A")
      run.publish!([stage(run, "jawiki_articles.txt", "A\n")])
      expect(Dir.children(out)).to include(*kept)
      expect(Dir.children(out)).not_to include("jawiki_articles-3.jsonl")
    end

    it "stops instead of replacing anything when the previous manifest is not one" do
      out = File.join(@dir, "out")
      FileUtils.mkdir_p(out)
      File.write(File.join(out, "jawiki_articles.manifest.json"), "{not json")
      run = new_run(%w[A])
      run.written("A")
      expect { run.publish!([stage(run, "jawiki_articles.txt", "A\n")]) }
        .to raise_error(Wp2txt::FileIOError, /not a manifest/)
      expect(File.read(File.join(out, "jawiki_articles.manifest.json"))).to eq("{not json")
      expect(File.exist?(File.join(out, "jawiki_articles.txt"))).to be(false)
    end

    it "accepts only files staged by this run" do
      run = new_run(%w[A])
      run.written("A")
      outside = File.join(@dir, "jawiki_articles.txt")
      File.write(outside, "x")
      expect { run.publish!([outside]) }.to raise_error(ArgumentError, /not an output file/)
      link = File.join(stage(run, "jawiki_articles-1.txt", "x").then { |p| File.dirname(p) }, "jawiki_articles-2.txt")
      File.symlink(outside, link)
      expect { run.publish!([link]) }.to raise_error(ArgumentError, /not an output file/)
    end

    it "leaves alone a manifest another run published after this one started" do
      slow = new_run(%w[A])
      quick = new_run(%w[A])
      quick.written("A")
      quick.publish!([stage(quick, "jawiki_articles.txt", "quick\n")])

      stage(slow, "jawiki_articles.txt", "partial")
      slow.abandon!
      expect(manifest(quick)["run_id"]).to eq(quick.run_id)
    end

    it "sets the previous manifest aside when a run is abandoned" do
      first = new_run(%w[A])
      first.written("A")
      first.publish!([stage(first, "jawiki_articles.txt", "A\n")])

      failed = new_run(%w[A])
      stage(failed, "jawiki_articles.txt", "partial")
      failed.abandon!
      expect(File.exist?(failed.manifest_path)).to be(false)
      expect(File.directory?(failed.staging_dir)).to be(false)
      expect(File.read(File.join(File.dirname(failed.manifest_path), "jawiki_articles.txt"))).to eq("A\n")
    end
  end

  describe "extracting requested articles" do
    let(:extractor) do
      Object.new.extend(Wp2txt::Extractor).tap do |e|
        e.extend(Wp2txt)
        e.extend(Wp2txt::Formatter)
        def e.set_source_fields(article, page_id, revision_id, _raw, _config)
          article.page_id = page_id
          article.revision_id = revision_id
        end

        # Progress lines are not under test
        def e.puts(*) = nil
      end
    end
    let(:normalizer) { Wp2txt::TitleNormalizer.new(Wp2txt::SiteInfo.parse(MultistreamFixture::FIXTURE_HEADER)) }

    # A dump laid out like the fixture, from [title, text, redirect target] rows
    def dump_of(pages)
      header = bzip2(MultistreamFixture::FIXTURE_HEADER)
      xml = pages.each_with_index.map do |(title, text, redirect), i|
        page_xml(id: i + 1, ns: 0, title: title, text: text, redirect: redirect)
      end
      dump = File.join(@dir, "custom.xml.bz2")
      File.binwrite(dump, header + bzip2(xml.join) + bzip2(MultistreamFixture::FIXTURE_FOOTER))
      index_path = File.join(@dir, "custom-index.txt")
      File.write(index_path, pages.each_with_index.map { |(title, _), i| "#{header.bytesize}:#{i + 1}:#{title}" }.join("\n") + "\n")
      [dump, index_path]
    end

    def extract(dump, index_path, titles, config = { format: :text }, follow: true)
      manager = instance_double(Wp2txt::DumpManager, verified_full_dump: dump)
      requests = extractor.normalize_requests(titles, normalizer)
      index = Wp2txt::MultistreamIndex.new(index_path, use_cache: false, show_progress: false,
                                                       target_titles: extractor.lookup_titles(requests))
      run = new_run(requests.keys)
      writer = extractor.staged_writer(run, { file_size: 0 }, config[:format])
      extractor.extract_requests(manager, index_path, index, requests, run, writer, config,
                                 normalizer: normalizer, follow_redirects: follow)
      run.publish!(writer.close)
      run
    end

    def output_of(run, ext = "txt")
      File.read(File.join(File.dirname(run.manifest_path), "jawiki_articles.#{ext}"))
    end

    it "writes what it read and records the titles the index lacks" do
      run = extract(*create_fixture(@dir), ["Film A", "Nowhere"])
      expect(run.counts).to include(requested: 2, written: 1, failed: 1)
      expect(run.exit_code).to eq(2)
      expect(output_of(run)).to include("Story here.")
    end

    it "looks titles up the way MediaWiki writes them, keeping the title asked for" do
      run = extract(*create_fixture(@dir), ["film_A", "Film A"])
      expect(run.results.keys).to eq(["film_A"])
      expect(run.results["film_A"]).to include(status: :written, title: "Film A")
    end

    it "keeps apart titles whose first letter's case mapping may differ from MediaWiki's" do
      requests = extractor.normalize_requests(%w[ßeta SSeta], normalizer)
      expect(requests.keys).to eq(%w[ßeta SSeta])
    end

    it "keeps apart listed pages with different IDs, even when their titles normalize alike" do
      requests = extractor.normalize_requests(["Film_A", "Film A"], normalizer, ids: { "Film_A" => 1, "Film A" => 2 })
      expect(requests.size).to eq(2)
    end

    it "refuses a page whose ID differs from the one the index gives" do
      dump, index_path = dump_of([["Twin", "text", nil]])
      File.write(index_path, File.read(index_path).sub(":1:Twin", ":99:Twin"))
      run = extract(dump, index_path, ["Twin"])
      expect(run.results["Twin"]).to include(status: :failed, reason: :index_mismatch)
    end

    it "does not report an article cut short by broken bzip2 data as extracted" do
      dump, index_path = create_fixture(@dir)
      data = File.binread(dump)
      offsets = File.readlines(index_path).map { |l| l.split(":").first.to_i }.uniq
      # Cut the first article stream short while keeping the file's layout
      broken = data[0...offsets[0]] + data[offsets[0]...offsets[1] - 40] + ("\0" * 40) + data[offsets[1]..]
      File.binwrite(dump, broken)

      run = extract(dump, index_path, ["Film A", "Category:Films"])
      expect(run.results["Film A"]).to include(status: :failed, reason: :truncated)
      expect(run.results["Category:Films"]).to include(status: :written)
      expect(run.exit_code).to eq(2)
    end

    it "records an indexed title missing from its range as an index mismatch" do
      dump, index_path = create_fixture(@dir)
      offset = File.readlines(index_path).first.split(":").first
      File.write(index_path, File.read(index_path) + "#{offset}:99:Ghost\n")
      run = extract(dump, index_path, ["Ghost"])
      expect(run.results["Ghost"]).to include(status: :failed, reason: :index_mismatch)
      expect(run.exit_code).to eq(1)
    end

    it "counts an article left out by --skip-empty as skipped, not written and not failed" do
      config = { format: :text, sections: ["Nonexistent section"], skip_empty: true }
      run = extract(*create_fixture(@dir), ["Film A"], config)
      expect(run.counts).to include(written: 0, skipped_empty: 1, failed: 0)
      expect(run.exit_code).to eq(0)
    end

    describe "redirects" do
      let(:pages) do
        [["Target", "The article.", nil], ["Short", "#REDIRECT [[Target]]", "Target"],
         ["Chain", "#REDIRECT [[Short]]", "Short"], ["Loop", "#REDIRECT [[Loop]]", "Loop"],
         ["Lost", "#REDIRECT [[Nowhere]]", "Nowhere"], ["Odd", "#REDIRECT [[Special:Random]]", "Special:Random"]]
      end

      it "writes the article a redirect points to, under the title asked for" do
        run = extract(*dump_of(pages), ["Short"], { format: :json })
        expect(run.results["Short"]).to include(status: :written, title: "Target", redirect: "Target")
        record = JSON.parse(output_of(run, "jsonl"))
        expect(record).to include("title" => "Target", "requested_title" => "Short")
      end

      it "writes an article once for all the requests that come to it" do
        run = extract(*dump_of(pages), %w[Target Short])
        expect(run.counts).to include(requested: 2, written: 2, records: 1)
        expect(run.results["Short"]).to include(status: :written, same_as: "Target")
        expect(output_of(run).scan("The article.").size).to eq(1)
      end

      {
        "Chain" => "chain", "Loop" => "cycle", "Lost" => "missing", "Odd" => "foreign"
      }.each do |title, kind|
        it "does not follow a redirect further than one step: #{kind}" do
          run = extract(*dump_of(pages), [title])
          expect(run.results[title]).to include(status: :failed, reason: :redirect_unresolved)
          expect(run.results[title][:detail]).to start_with(kind)
          expect(run.exit_code).to eq(1)
        end
      end

      it "follows a redirect to a section of an article, keeping the section" do
        run = extract(*dump_of(pages + [["Part", "#REDIRECT [[Target#History]]", "Target#History"]]), ["Part"])
        expect(run.results["Part"]).to include(status: :written, title: "Target", redirect_section: "History")
      end

      it "does not follow a redirect to a section of its own page" do
        run = extract(*dump_of(pages + [["Self", "#REDIRECT [[#Top]]", "#Top"]]), ["Self"])
        expect(run.results["Self"]).to include(status: :failed, reason: :redirect_unresolved)
      end

      it "writes the redirect page itself, with where it points, when told not to follow" do
        run = extract(*dump_of(pages), ["Short"], { format: :text, redirect: true }, follow: false)
        expect(run.results["Short"]).to include(status: :written, title: "Short", redirect: "Target")
        expect(output_of(run)).to include("[[Short]]").and include("Target")
      end
    end
  end

  describe "a targeted extraction from the command line" do
    let(:app) do
      Object.new.tap do |a|
        a.extend(Wp2txt, Wp2txt::CliUI, Wp2txt::Formatter, Wp2txt::Extractor)
        a.instance_variable_set(:@quiet, true)
        a.instance_variable_set(:@no_color, true)
        def a.set_source_fields(article, page_id, revision_id, _raw, _config)
          article.page_id = page_id
          article.revision_id = revision_id
        end

        # Defined by the command (bin/wp2txt)
        def a.parse_markers_option(_value)
          [:all]
        end
      end
    end
    let(:out) { File.join(@dir, "cli-out").tap { |d| FileUtils.mkdir_p(d) } }

    before do
      dump, index_path = create_fixture(@dir)
      snapshot = instance_double(Wp2txt::DumpSnapshot, to_h: { lang: "ja", date: "20260101", snapshot: "abc" },
                                                       index_file: Wp2txt::DumpSnapshot::FileInfo.new(sha1: "a" * 40),
                                                       time: Time.utc(2026, 1, 1))
      manager = instance_double(Wp2txt::DumpManager, download_index: index_path, snapshot: snapshot, snapshot_origin: :checked,
                                                     verified_full_dump: dump, cached_multistream_path: dump,
                                                     site_info: Wp2txt::SiteInfo.parse(MultistreamFixture::FIXTURE_HEADER))
      allow(Wp2txt::DumpManager).to receive(:new).and_return(manager)
      allow(Wp2txt::CLI).to receive(:config).and_return(double(dump_expiry_days: 30))
    end

    def run_cli(titles)
      result = nil
      expect do
        result = app.extract_specific_articles(lang: "ja", articles: titles, output_dir: out, format: "text",
                                               file_size: 0, cache_dir: @dir)
      end.to output.to_stdout
      result
    end

    it "publishes the output with a manifest and exits with 2 when a title is missing" do
      expect { expect(run_cli("Film A,Nowhere")).to eq(2) }.to output.to_stderr
      manifest = JSON.parse(File.read(File.join(out, "jawiki_articles.manifest.json")))
      expect(manifest["source"]).to include("snapshot" => "abc", "chosen" => "checked")
      expect(manifest["output_files"]).to eq(["jawiki_articles.txt"])
    end

    it "leaves the previous output alone when an empty category is only previewed" do
      run_cli("Film A")
      before = Dir.children(out).sort.to_h { |name| [name, File.read(File.join(out, name))] }
      empty = Wp2txt::CategoryFetcher::Listing.new(articles: {}, categories: [{ name: "Empty", article_count: 0 }],
                                                   complete: true)
      fetcher = instance_double(Wp2txt::CategoryFetcher, fetch_listing: empty,
                                                         preview_of: { category: "Empty", depth: 0, subcategories: [],
                                                                       total_subcategories: 0, total_articles: 0 })
      allow(Wp2txt::CategoryFetcher).to receive(:new).and_return(fetcher)
      allow(app).to receive(:create_spinner).and_return(double(auto_spin: nil, success: nil, error: nil))
      code = nil
      expect do
        code = app.extract_category_articles(lang: "ja", from_category: "Empty", depth: 0, output_dir: out,
                                             dry_run: true, format: "text", file_size: 0, cache_dir: @dir)
      end.to output.to_stdout
      expect(code).to eq(0)
      # The category's own base is a different one; nothing at all changed
      expect(Dir.children(out).sort.to_h { |name| [name, File.read(File.join(out, name))] }).to eq(before)
    end

    it "exits with 1 and writes nothing when a category run needs a confirmation it cannot ask for" do
      run_cli("Film A")
      before = Dir.children(out).sort.to_h { |name| [name, File.read(File.join(out, name))] }
      empty = Wp2txt::CategoryFetcher::Listing.new(articles: {}, categories: [{ name: "Empty", article_count: 0 }],
                                                   complete: true)
      fetcher = instance_double(Wp2txt::CategoryFetcher, fetch_listing: empty,
                                                         preview_of: { category: "Empty", depth: 0, subcategories: [],
                                                                       total_subcategories: 0, total_articles: 0 })
      allow(Wp2txt::CategoryFetcher).to receive(:new).and_return(fetcher)
      allow(app).to receive(:create_spinner).and_return(double(auto_spin: nil, success: nil, error: nil))
      allow($stdin).to receive(:tty?).and_return(false)
      code = nil
      expect do
        code = app.extract_category_articles(lang: "ja", from_category: "Empty", depth: 0, output_dir: out,
                                             format: "text", file_size: 0, cache_dir: @dir)
      end.to output(/--yes/).to_stdout.and output(/confirmation/).to_stderr
      expect(code).to eq(1)
      expect(Dir.children(out).sort.to_h { |name| [name, File.read(File.join(out, name))] }).to eq(before)
    end

    def incomplete_fetcher(&during)
      partial = Wp2txt::CategoryFetcher::Listing.new(articles: { "Film A" => 1 }, categories: [], complete: false,
                                                     error: "Partial: 503")
      fetcher = instance_double(Wp2txt::CategoryFetcher)
      allow(fetcher).to receive(:fetch_listing) do
        during&.call
        raise Wp2txt::CategoryFetcher::IncompleteListing.new("the listing of Partial could not be read in full", partial)
      end
      allow(Wp2txt::CategoryFetcher).to receive(:new).and_return(fetcher)
      allow(app).to receive(:create_spinner).and_return(double(auto_spin: nil, success: nil, error: nil))
    end

    def run_category(**opts)
      code = nil
      expect do
        code = app.extract_category_articles(lang: "ja", from_category: "Partial", depth: 0, output_dir: out,
                                             format: "text", file_size: 0, cache_dir: @dir, **opts)
      end.to output.to_stderr
      code
    end

    def publish_category_run(text)
      run = Wp2txt::ExtractionRun.new(["Film A"], output_dir: out, base_name: "jawiki_Partial")
      run.written("Film A")
      FileUtils.mkdir_p(run.staging_dir)
      File.write(File.join(run.staging_dir, "jawiki_Partial.txt"), text)
      run.publish!([File.join(run.staging_dir, "jawiki_Partial.txt")])
      run
    end

    it "changes nothing when a dry run cannot list the category in full" do
      publish_category_run("earlier\n")
      incomplete_fetcher
      before = Dir.children(out).sort
      expect(run_category(dry_run: true)).to eq(1)
      expect(Dir.children(out).sort).to eq(before)
    end

    it "does not set aside a manifest published while its own listing was being read" do
      later = nil
      incomplete_fetcher { later = publish_category_run("later\n") }
      expect(run_category).to eq(1)
      expect(JSON.parse(File.read(later.manifest_path))["run_id"]).to eq(later.run_id)
    end

    it "exits with 1, keeps no staging directory and sets the previous manifest aside when writing fails" do
      run_cli("Film A")
      allow_any_instance_of(Wp2txt::OutputWriter).to receive(:write).and_raise(Wp2txt::FileIOError, "Disk full")
      expect { expect(run_cli("Film A")).to eq(1) }.to output(/Disk full/).to_stderr
      expect(Dir.children(out)).not_to include(a_string_matching(/\A\.wp2txt-/))
      expect(File.exist?(File.join(out, "jawiki_articles.manifest.json"))).to be(false)
    end
  end
end
