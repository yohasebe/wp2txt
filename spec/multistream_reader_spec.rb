# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "support/multistream_fixture"
require "wp2txt/multistream"

RSpec.describe Wp2txt::MultistreamReader do
  include MultistreamFixture

  around do |example|
    Dir.mktmpdir("wp2txt-reader-") do |dir|
      @dir = dir
      example.run
    end
  end

  # Build a dump from a list of streams, each a string of XML, and an index
  # listing the given titles at the offset of the stream holding them.
  def write_dump(streams, titles_by_stream)
    compressed = streams.map { |xml| xml.is_a?(Hash) ? xml[:raw] : bzip2(xml) }
    dump = File.join(@dir, "dump.xml.bz2")
    File.binwrite(dump, compressed.join)
    offsets = compressed.each_with_index.map { |_, i| compressed[0...i].sum(&:bytesize) }
    lines = titles_by_stream.flat_map do |i, titles|
      titles.each_with_index.map { |t, j| "#{offsets[i]}:#{i * 10 + j + 1}:#{t}" }
    end
    index_path = File.join(@dir, "index.txt")
    File.write(index_path, lines.join("\n") + "\n")
    index = Wp2txt::MultistreamIndex.new(index_path, use_cache: false, show_progress: false)
    described_class.new(dump, index)
  end

  def page(title, text, id: 1, **opts)
    page_xml(id: id, ns: 0, title: title, text: text, **opts)
  end

  it "reads the pages of the first and the last range of a dump laid out by Wikimedia" do
    dump, index_path = create_fixture(@dir)
    reader = described_class.new(dump, Wp2txt::MultistreamIndex.new(index_path, use_cache: false,
                                                                                show_progress: false))
    expect(reader.extract_article("Film A")).to include(title: "Film A", id: 1, ns: 0, text_available: true)
    # The last range runs to the end of the file and so also holds </mediawiki>
    expect(reader.extract_article("Category:Films")).to include(title: "Category:Films", text: "Top category.\n")
  end

  it "treats a closing tag before the last range as a malformed range" do
    reader = write_dump([page("Early", "x", id: 1) + "</mediawiki>", page("Late", "y", id: 2)],
                        { 0 => ["Early"], 1 => ["Late"] })
    expect { reader.extract_article("Early") }.to raise_error(Wp2txt::StreamError, /malformed/)
    expect(reader.extract_article("Late")).to include(text: "y")
  end

  it "reads pages that share a stream with the dump header" do
    reader = write_dump([MultistreamFixture::FIXTURE_HEADER + page("Première", "Texte."), "</mediawiki>"],
                        { 0 => ["Première"] })
    expect(reader.extract_article("Première")).to include(text: "Texte.")
  end

  it "keeps reading the dump file it was given when the path gets another file" do
    reader = write_dump([page("Same", "old text")], { 0 => ["Same"] })
    other = File.join(@dir, "other.xml.bz2")
    File.binwrite(other, bzip2(page("Same", "new text")))
    File.rename(other, reader.multistream_path)
    expect(reader.extract_article("Same")).to include(text: "old text")
  end

  it "reports the redirect target the dump records" do
    reader = write_dump([page("Old", "#REDIRECT [[New]]", redirect: "New")], { 0 => ["Old"] })
    expect(reader.extract_article("Old")).to include(redirect: "New")
  end

  it "tells a suppressed text from an empty one" do
    suppressed = "<page><title>Gone</title><ns>0</ns><id>2</id><revision><id>3</id>" \
                 "<text deleted=\"deleted\" /></revision></page>"
    empty = "<page><title>Empty</title><ns>0</ns><id>4</id><revision><id>5</id><text /></revision></page>"
    reader = write_dump([suppressed + empty], { 0 => %w[Gone Empty] })
    expect(reader.extract_article("Gone")).to include(text: "", text_available: false)
    expect(reader.extract_article("Empty")).to include(text: "", text_available: true)
  end

  it "keeps multibyte text and replaces bytes that are not UTF-8" do
    xml = page("日本語", "本文@@です。").b.sub("@@".b, "\xFF".b)
    reader = write_dump([xml], { 0 => ["日本語"] })
    expect(reader.extract_article("日本語")[:text]).to eq("本文�です。")
  end

  it "refuses a range whose bzip2 data is cut short" do
    whole = bzip2(page("Cut", "a" * 50_000))
    reader = write_dump([{ raw: whole[0...-30] }], { 0 => ["Cut"] })
    expect { reader.extract_article("Cut") }.to raise_error(Wp2txt::StreamError, /incomplete or corrupt/)
  end

  it "refuses a range whose pages are not well-formed" do
    reader = write_dump(["<page><title>Open</title><ns>0</ns><id>1</id><revision><text>unclosed"],
                        { 0 => ["Open"] })
    expect { reader.extract_article("Open") }.to raise_error(Wp2txt::StreamError, /malformed/)
  end

  describe "#each_entry_result" do
    it "hands over each range's results before reading the next range" do
      reader = write_dump([page("One", "1", id: 1), page("Two", "2", id: 2)], { 0 => ["One"], 1 => ["Two"] })
      events = []
      allow(reader).to receive(:pages_at).and_wrap_original do |original, offset|
        events << [:read, offset]
        original.call(offset)
      end
      entries = %w[One Two].map { |t| reader.index.find_by_title(t) }
      reader.each_entry_result(entries) { |entry, _page, _error| events << [:yield, entry[:title]] }
      expect(events.map(&:first)).to eq(%i[read yield read yield])
    end

    it "calls before_fork before each parallel batch" do
      reader = write_dump([page("One", "1", id: 1), page("Two", "2", id: 2)], { 0 => ["One"], 1 => ["Two"] })
      entries = %w[One Two].map { |t| reader.index.find_by_title(t) }
      forks = 0
      results = reader.each_entry_result(entries, num_processes: 2, before_fork: -> { forks += 1 }).to_a
      expect(results.map { |e, page, _| [e[:title], page[:text]] }).to eq([%w[One 1], %w[Two 2]])
      expect(forks).to eq(1)
    end

    let(:reader) do
      write_dump([page("Good", "ok", id: 1) + page("Also good", "", id: 2),
                  { raw: bzip2(page("Bad", "b" * 50_000, id: 3))[0...-30] }],
                 { 0 => ["Good", "Also good", "Not in range"], 1 => ["Bad"] })
    end

    [1, 2].each do |procs|
      it "reports a page, a missing page, or the failure of its range for every entry (#{procs} process)" do
        entries = %w[Good Also\ good Not\ in\ range Bad].map { |t| reader.index.find_by_title(t) }
        results = reader.each_entry_result(entries, num_processes: procs)
                        .to_h { |entry, page, error| [entry[:title], [page&.dig(:title), error && [error[:reason], error[:message][/incomplete/]]]] }
        expect(results).to eq(
          "Good" => ["Good", nil], "Also good" => ["Also good", nil],
          "Not in range" => [nil, nil], "Bad" => [nil, [:truncated, "incomplete"]]
        )
      end
    end
  end
end
