# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../lib/wp2txt/cli"
require "tmpdir"

# Options of the targeted extraction modes (--articles, --articles-file, --from-category)
RSpec.describe Wp2txt::CLI do
  around do |example|
    Dir.mktmpdir("wp2txt-cli-") do |dir|
      @dir = dir
      example.run
    end
  end

  def parse(*args)
    described_class.parse_options([*args, "-o", @dir])
  end

  def rejected(*args)
    suppress_stderr { expect { parse(*args) }.to raise_error(SystemExit) }
  end

  let(:titles_file) { File.join(@dir, "titles.txt").tap { |p| File.write(p, "Tokyo\nWashington, D.C.\n") } }

  it "accepts a file of titles with --lang" do
    expect(parse("--lang=en", "--articles-file=#{titles_file}")[:articles_file]).to eq(titles_file)
  end

  it "rejects a file of titles that does not exist, or without --lang" do
    rejected("--lang=en", "--articles-file=#{File.join(@dir, 'missing.txt')}")
    rejected("--articles-file=#{titles_file}")
  end

  it "takes one targeted mode at a time" do
    rejected("--lang=en", "--articles=Tokyo", "--articles-file=#{titles_file}")
    rejected("--lang=en", "--articles=Tokyo", "--from-category=Cities")
  end

  it "takes the redirect option only with a targeted mode" do
    expect(parse("--lang=en", "--articles=Tokyo", "--no-follow-redirects")[:no_follow_redirects]).to be(true)
    rejected("--lang=en", "--no-follow-redirects")
  end

  it "takes the incomplete-listing option only with --from-category" do
    expect(parse("--lang=en", "--from-category=Cities", "--allow-incomplete-category")[:allow_incomplete_category]).to be(true)
    rejected("--lang=en", "--articles=Tokyo", "--allow-incomplete-category")
  end

  %w[--section-stats --build-index --no-turbo].each do |option|
    it "rejects #{option}, which works on a whole dump, with a targeted mode" do
      rejected("--lang=en", "--articles=Tokyo", option)
    end
  end

  it "takes a dump date only as YYYYMMDD" do
    expect(parse("--lang=en", "--articles=Tokyo", "--dump-date=20261101")[:dump_date]).to eq("20261101")
    rejected("--lang=en", "--articles=Tokyo", "--dump-date=2026-11-01")
  end
end
