# frozen_string_literal: true

require_relative "spec_helper"
require "webmock/rspec"
require "json"

# Listing categories through a simulated MediaWiki API: categories are held
# by page ID, members are served two per page with continuation, and any
# request can be made to fail.
RSpec.describe Wp2txt::CategoryFetcher do
  # title => { id:, members: [[ns, title, pageid], ...] }
  def wiki(categories)
    @categories = categories
    @failures = {}
    @requests = []
    stub_request(:get, /\w+\.wikipedia\.org\/w\/api\.php/).to_return do |request|
      params = URI.decode_www_form(request.uri.query).to_h
      @requests << params
      failure = @failures[[params["cmpageid"]&.to_i, params["cmcontinue"]]]
      next failure if failure

      { status: 200, body: JSON.generate(answer(params)) }
    end
  end

  def fail_at(page_id, continue_token = nil, response)
    @failures[[page_id, continue_token]] = response
  end

  def answer(params)
    if params["titles"]
      cat = @categories[params["titles"]]
      page = cat ? { "pageid" => cat[:id], "ns" => 14, "title" => params["titles"] } : { "ns" => 14, "title" => params["titles"], "missing" => true }
      return { "query" => { "pages" => [page] } }
    end

    _, cat = @categories.find { |_, c| c[:id] == params["cmpageid"].to_i }
    start = params["cmcontinue"].to_i
    members = cat[:members].map { |ns, title, id| { "pageid" => id, "ns" => ns, "title" => title } }
    body = { "batchcomplete" => true, "query" => { "categorymembers" => members[start, 2] || [] } }
    body["continue"] = { "cmcontinue" => (start + 2).to_s, "continue" => "-||" } if start + 2 < members.size
    body
  end

  before do
    WebMock.enable!
    WebMock.disable_net_connect!
  end

  after do
    WebMock.reset!
    WebMock.allow_net_connect!
  end

  def fetcher(category, depth: 0, lang: "en")
    described_class.new(lang, category, max_depth: depth).tap { |f| allow(f).to receive(:sleep) }
  end

  describe "#initialize" do
    it "keeps the category name without a Category: prefix" do
      expect(described_class.new("en", "  category:Japanese cities ").category).to eq("Japanese cities")
      expect(described_class.new("en", "Test").max_depth).to eq(0)
    end
  end

  describe "listing a category" do
    it "lists every article through all continuation, with page IDs" do
      wiki("Category:Cities" => { id: 1, members: [[0, "Tokyo", 10], [0, "Osaka", 11], [0, "Kyoto", 12],
                                                   [0, "Nara", 13], [0, "Kobe", 14]] })
      listing = fetcher("Cities").fetch_listing
      expect(listing.articles).to eq("Tokyo" => 10, "Osaka" => 11, "Kyoto" => 12, "Nara" => 13, "Kobe" => 14)
      expect(listing.complete).to be(true)
      expect(@requests.map { |r| r["continue"] }).to eq([nil, nil, "-||", "-||"])
    end

    it "reads the listing once for the preview and the articles" do
      wiki("Category:Cities" => { id: 1, members: [[0, "Tokyo", 10]] })
      f = fetcher("Cities")
      expect(f.fetch_preview).to include(total_articles: 1, total_subcategories: 0)
      expect(f.fetch_articles).to eq(["Tokyo"])
      expect(@requests.size).to eq(2)
    end

    it "follows subcategories by page ID, whatever the wiki calls the namespace" do
      wiki("Category:Wurzel" => { id: 1, members: [[0, "A", 10], [14, "Kategorie:Kind", 2]] },
           "Kategorie:Kind" => { id: 2, members: [[0, "B", 11]] })
      listing = fetcher("Wurzel", depth: 1, lang: "de").fetch_listing
      expect(listing.articles.keys).to eq(%w[A B])
      expect(listing.categories.map { |c| c[:name] }).to eq(%w[Wurzel Kind])
      expect(@requests.map { |r| r["cmpageid"] }.compact).to eq(%w[1 2])
    end

    it "takes a category named with a local namespace prefix" do
      wiki("Kategorie:Wurzel" => { id: 1, members: [[0, "A", 10]] })
      expect(fetcher("Kategorie:Wurzel", lang: "de").fetch_articles).to eq(["A"])
    end

    [["A", "B"], ["B", "A"]].each do |order|
      it "reaches what lies within the depth, whichever path the API lists first (#{order.join(', ')})" do
        # Root -> A -> B -> C and Root -> B -> C: C is two steps from Root
        members = order.map { |name| [14, "Category:#{name}", name == "A" ? 2 : 3] }
        wiki("Category:Root" => { id: 1, members: members },
             "Category:A" => { id: 2, members: [[14, "Category:B", 3]] },
             "Category:B" => { id: 3, members: [[14, "Category:C", 4]] },
             "Category:C" => { id: 4, members: [[0, "Film A", 10]] })
        expect(fetcher("Root", depth: 2).fetch_articles).to eq(["Film A"])
      end
    end

    it "stops at the depth asked for and visits each category once" do
      wiki("Category:Root" => { id: 1, members: [[0, "R", 10], [14, "Category:Sub", 2]] },
           "Category:Sub" => { id: 2, members: [[0, "S", 11], [14, "Category:Root", 1], [14, "Category:Deep", 3]] },
           "Category:Deep" => { id: 3, members: [[0, "D", 12]] })
      expect(fetcher("Root", depth: 1).fetch_articles).to eq(%w[R S])
      expect(@requests.count { |r| r["cmpageid"] == "1" }).to eq(1)
    end

    it "keeps titles in other scripts and with punctuation as the API gives them" do
      wiki("Category:日本の都市" => { id: 1, members: [[0, "東京都", 10], [0, "Washington, D.C.", 11]] })
      expect(fetcher("日本の都市", lang: "ja").fetch_articles).to eq(["東京都", "Washington, D.C."])
    end

    it "reports a category that does not exist instead of an empty one" do
      wiki({})
      expect { fetcher("Nowhere").fetch_listing }.to raise_error(described_class::CategoryNotFound, /Nowhere/)
    end
  end

  describe "a listing that cannot be read in full" do
    def expect_incomplete(f)
      error = nil
      expect { f.fetch_listing }.to raise_error(described_class::IncompleteListing) { |e| error = e }
      expect(error.listing.complete).to be(false)
      error.listing
    end

    let(:cities) { { "Category:Cities" => { id: 1, members: [[0, "Tokyo", 10], [0, "Osaka", 11], [0, "Kyoto", 12]] } } }

    it "carries what was read before a failing page" do
      wiki(cities)
      fail_at(1, "2", { status: 503 })
      listing = nil
      expect { listing = expect_incomplete(fetcher("Cities")) }.to output(/attempt/).to_stderr
      expect(listing.articles.keys).to eq(%w[Tokyo Osaka])
      expect(listing.error).to include("Cities")
    end

    {
      "an API error" => { status: 200, body: JSON.generate("error" => { "code" => "x", "info" => "Bad request" }) },
      "a response that is not JSON" => { status: 200, body: "<html>" },
      "a response without the member list" => { status: 200, body: JSON.generate("query" => {}) },
      "a client error" => { status: 403 }
    }.each do |label, response|
      it "after #{label}" do
        wiki(cities)
        fail_at(1, nil, response)
        expect(expect_incomplete(fetcher("Cities")).articles).to be_empty
      end
    end

    it "keeps reporting the failure when asked again" do
      wiki(cities)
      fail_at(1, "2", { status: 200, body: JSON.generate("query" => "broken") })
      f = fetcher("Cities")
      expect_incomplete(f)
      expect { f.fetch_articles }.to raise_error(described_class::IncompleteListing)
    end

    it "when the continuation does not advance" do
      wiki(cities)
      fail_at(1, "2", { status: 200, body: JSON.generate("query" => { "categorymembers" => [] },
                                                         "continue" => { "cmcontinue" => "2", "continue" => "-||" }) })
      expect_incomplete(fetcher("Cities"))
    end
  end
end
