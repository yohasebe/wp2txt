# frozen_string_literal: true

require "spec_helper"
require "wp2txt/template_patterns"
require "wp2txt/template_expander"

RSpec.describe Wp2txt::TemplatePatterns do
  let(:data) do
    {
      "wikis" => {
        "xx" => {
          "templates" => {
            "Lang-de" => { "p" => "Deutsch: {1}" },
            "Langx" => { "code_arg" => 1, "p" => "{2}", "by_code" => { "de" => "Deutsch: {2}", "fr" => "Französisch: {2}" } },
            "Link" => { "code_arg" => 2, "p" => "{1}", "by_code" => { "de" => "{1} (deutsch)" }, "replaces" => { "label" => "1" } },
            "Cite web" => { "p" => "{1}" },
            "Circa" => { "p" => "c. {1} – c. {2}", "p1" => "c. {1}" },
            "Reading" => { "p" => "{1} ({2})" },
            "Iw" => { "code_arg" => 3, "p" => "{2}", "by_code" => { "en" => "{2} [en]" }, "fallback" => { "2" => "1" } },
            "Ill" => { "p" => "{2}", "fallback" => { "2" => "1" }, "replaces" => { "label" => "2" } },
            "Count" => { "p" => "THREE {1}", "p1" => "ONE {1}", "p2" => "TWO {1}" },
            "Known" => { "p" => "{1}" },
            "Height" => { "p" => "{1} m", "n" => 1 },
            "Start date" => { "p" => "{1}", "n" => 1 },
            "Lang" => { "code_arg" => 1, "p" => "{2}", "n" => 2 },
            "Some langs" => { "code_arg" => 1, "p" => "{2}", "n" => 2, "codes" => %w[de grc] },
            "Zh" => { "p" => "Chinese: {1}", "replaces" => { "s" => "1", "t" => "1" }, "ignores" => %w[link],
                      "with" => { "lit" => "Chinese: {1}, lit. {lit}", "lc" => "chinese: {1}", "sm" => "Chinese: {1}" },
                      "off" => { "lc" => %w[no NO] }, "shows" => %w[s t lit rm sep] },
            "Auy" => { "p" => "{1}, {2}", "with" => { "bio" => "{1}" } },
            "Enlink" => { "p" => "({3}:{2})", "p2" => "({2})", "with" => { "p" => "{3}:{2}" } },
            "Infobox thing" => { "p" => "" },
            "Infobox thing/link" => { "p" => "{1}" },
            "Box" => { "p" => "" },
            "Range" => { "p" => "{1} {2}{3}", "p2" => "{1} {2}", "with" => { "to" => "{1} to {to} {2}{3}", "alt" => "{alt}" },
                         "shows" => %w[to alt] }
          },
          "aliases" => { "Lde" => "Lang-de" }
        }
      }
    }
  end

  around do |example|
    saved = described_class.instance_variable_get(:@data)
    described_class.instance_variable_set(:@data, data)
    example.run
  ensure
    described_class.instance_variable_set(:@data, saved)
  end

  def render(lang, name, *parts)
    definition = described_class.lookup(lang, name)
    definition && described_class.render(definition, Wp2txt::TemplateArgs.parse(parts))
  end

  it "finds a template by its name as MediaWiki matches it, or by a name that redirects to it" do
    expect(described_class.lookup("xx", "lang-de")).to eq(data.dig("wikis", "xx", "templates", "Lang-de"))
    expect(described_class.lookup("xx", " cite_web ")).to eq(data.dig("wikis", "xx", "templates", "Cite web"))
    expect(described_class.lookup("xx", "lde")).to eq(data.dig("wikis", "xx", "templates", "Lang-de"))
    expect(described_class.lookup("xx", "Unknown")).to be_nil
    expect(described_class.lookup("yy", "Lang-de")).to be_nil
  end

  it "puts the arguments in the pattern's slots" do
    expect(render("xx", "Lang-de", "Wort")).to eq("Deutsch: Wort")
  end

  it "uses the pattern for the language code given, and the plain one for other codes" do
    expect(render("xx", "Langx", "fr", "mot")).to eq("Französisch: mot")
    expect(render("xx", "Langx", "DE", "Wort")).to eq("Deutsch: Wort")
    expect(render("xx", "Langx", "qq", "x")).to eq("x")
  end

  it "uses the pattern for as many arguments as the call gives" do
    expect(render("xx", "Circa", "1550")).to eq("c. 1550")
    expect(render("xx", "Circa", "1550", "1560")).to eq("c. 1550 – c. 1560")
  end

  it "does not render a call with more arguments than the pattern was learned with" do
    expect(render("xx", "Height", "185")).to eq("185 m")
    expect(render("xx", "Height", "29", "4", "2000")).to be_nil
    expect(render("xx", "Height", "Ada")).to be_nil
    expect(render("xx", "Lang", "grc", "λόγος")).to eq("λόγος")
    expect(render("xx", "Lang", "grc", "λόγος", "logos")).to be_nil
  end

  it "renders a code pattern learned from n arguments only for calls of that shape and its codes" do
    expect(render("xx", "Lang", "grc")).to be_nil
    expect(render("xx", "Lang", "grc", "λόγος", "italic=no")).to be_nil
    expect(render("xx", "Lang", "grc", "")).to be_nil
    expect(render("xx", "Lang", "2=λόγος")).to be_nil
    expect(render("xx", "Some langs", "GRC", "λόγος")).to eq("λόγος")
    expect(render("xx", "Some langs", "fr", "mot")).to be_nil
  end

  describe "named arguments" do
    it "uses the pattern where the named arguments change nothing, stand in for an argument, or are not known" do
      expect(render("xx", "Zh", "字", "link=no")).to eq("Chinese: 字")
      expect(render("xx", "Zh", "s=字")).to eq("Chinese: 字")
      expect(render("xx", "Zh", "字", "lit=")).to eq("Chinese: 字")
      expect(render("xx", "Zh", "字", "mode=x")).to eq("Chinese: 字")
    end

    it "uses the pattern learned with a named argument where the call gives no other, its last value" do
      expect(render("xx", "Zh", "字", "lit=word")).to eq("Chinese: 字, lit. word")
      expect(render("xx", "Zh", "字", "lit=old", "lit=new", "link=no")).to eq("Chinese: 字, lit. new")
      expect(render("xx", "Zh", "字", "lit=word", "mode=x")).to eq("Chinese: 字, lit. word")
    end

    it "uses the pattern learned with a named argument for a call of fewer arguments, where it has their slots" do
      expect(render("xx", "Range", "252", "to=381", "m")).to eq("252 to 381 m")
      expect(render("xx", "Range", "2018", "alt=in 2018")).to eq("in 2018")
    end

    it "reads a setting given a value the template reads as off as off" do
      expect(render("xx", "Zh", "字", "lc=no")).to eq("Chinese: 字")
      expect(render("xx", "Zh", "字", "lc=NO")).to eq("Chinese: 字")
      expect(render("xx", "Zh", "字", "lc=yes")).to eq("chinese: 字")
    end

    it "follows the pattern with the values shown, each once, where no pattern has the named arguments given" do
      expect(render("xx", "Zh", "字", "rm=zi", "lit=word")).to eq("Chinese: 字 zi word")
      expect(render("xx", "Zh", "s=字", "lit=word")).to eq("Chinese: 字 word")
      expect(render("xx", "Zh", "s=字", "rm=字")).to eq("Chinese: 字")
    end

    it "keeps each value given in place of the same argument" do
      expect(render("xx", "Zh", "s=字", "t=體")).to eq("Chinese: 字 體")
      expect(render("xx", "Zh", "s=字", "t=體", "rm=zi")).to eq("Chinese: 字 體 zi")
      expect(render("xx", "Zh", "s=字", "t=[[字]]")).to eq("Chinese: 字")
    end

    it "does not add a value that holds no word or number" do
      expect(render("xx", "Zh", "字", "rm=zi", "sep=、")).to eq("Chinese: 字 zi")
    end

    it "does not use a pattern learned with a named argument that leaves out an argument without showing its own" do
      expect(render("xx", "Auy", "Vent.", "1807", "bio=bot")).to eq("Vent., 1807")
    end

    it "does not use a pattern learned with a named argument where an argument the call leaves empty is joined to its text" do
      expect(render("xx", "Enlink", "Resident (title)", "Resident", "p=off")).to eq("(Resident)")
      expect(render("xx", "Enlink", "Handwerksordnung", "Gesetz", "de", "p=off")).to eq("de:Gesetz")
    end

    it "uses the pattern for settings given together that show no value of their own" do
      expect(render("xx", "Zh", "字", "lc=yes", "sm=y")).to eq("Chinese: 字")
    end

    it "does not render a code pattern learned from n arguments for a named argument not known to change nothing" do
      expect(render("xx", "Lang", "grc", "λόγος", "italic=no")).to be_nil
    end

    it "shows nothing for a template shown only as blocks, whatever it is given" do
      expect(render("xx", "Box", "x", "style=y")).to eq("")
    end
  end

  it "does not take a number for a language code" do
    expect(render("xx", "Langx", "2000", "5")).to be_nil
    expect(render("xx", "Langx", "de", "Wort")).to eq("Deutsch: Wort")
  end

  it "leaves out brackets that hold no argument" do
    expect(render("xx", "Reading", "東京")).to eq("東京")
    expect(render("xx", "Reading", "東京", "とうきょう")).to eq("東京 (とうきょう)")
  end

  it "shows a named label in place of the argument it replaces" do
    expect(render("xx", "Link", "Title", "de", "Titel")).to eq("Title (deutsch)")
    expect(render("xx", "Link", "Title", "de", "Titel", "label=Shown")).to eq("Shown (deutsch)")
    expect(render("xx", "Link", "Title", "de", "Titel", "label=")).to eq("Title (deutsch)")
  end

  it "shows another argument in place of one left empty, as the template does" do
    expect(render("xx", "Iw", "Title", "Label", "en", "Other")).to eq("Label [en]")
    expect(render("xx", "Iw", "Title", "", "en", "Other")).to eq("Title [en]")
    expect(render("xx", "Iw", "Title")).to eq("Title")
  end

  it "prefers a named label to the argument it replaces, even where that argument is left empty" do
    expect(render("xx", "Ill", "Title", "", "label=Shown")).to eq("Shown")
    expect(render("xx", "Ill", "Title", "")).to eq("Title")
  end

  it "keeps brackets and spaces that an argument holds" do
    expect(render("xx", "Known", "()")).to eq("()")
    expect(render("xx", "Reading", "a  b", "")).to eq("a  b")
  end

  it "keeps the spaces around an unnamed argument" do
    expect(render("xx", "Lang-de", " Wort ")).to eq("Deutsch:  Wort ")
  end

  describe "with templates inside arguments" do
    it "keeps an equals sign an inner template shows as text" do
      expect(Wp2txt::TemplateExpander.new(lang: "xx", literal_equals: "\u{FDD1}").expand("{{Known|{{Known|1=a=b}}}}"))
        .to eq("a\u{FDD1}b")
    end
  end

  it "reads the data the same way from any Ractor" do
    expect(Ractor.shareable?(described_class::DATA)).to be(true)
  end

  describe "in the template expander" do
    it "counts an empty last argument as given" do
      expect(Wp2txt::TemplateExpander.new(lang: "xx").expand("{{Count|x|}}")).to eq("TWO x")
    end

    it "chooses the pattern for a language code given by a template in the argument" do
      expect(Wp2txt::TemplateExpander.new(lang: "xx").expand("{{Langx|{{Known|de}}|Wort}}")).to eq("Deutsch: Wort")
    end

    it "renders known templates of the dump's edition" do
      expect(Wp2txt::TemplateExpander.new(lang: "xx").expand("a {{lang-de|Wort}} b")).to eq("a Deutsch: Wort b")
    end

    it "keeps citations removed, whatever the patterns say" do
      expect(Wp2txt::TemplateExpander.new(lang: "xx").expand("a{{Cite web|x}}b")).to eq("ab")
    end

    it "leaves a template shown as a block marker to the markers" do
      expect(Wp2txt::TemplateExpander.new(lang: "xx", preserve_unknown: true).expand("a{{Infobox thing|name=x}}b"))
        .to eq("a{{Infobox thing|name=x}}b")
    end

    it "uses the pattern of a template named like a block that shows text, and of one holding a block" do
      expander = Wp2txt::TemplateExpander.new(lang: "xx", preserve_unknown: true)
      expect(expander.expand("a{{Infobox thing/link|Album}}b")).to eq("aAlbumb")
      expect(expander.expand("a{{Auy|Vent.|1807|note={{Infobox thing}}}}b")).to eq("aVent., 1807b")
    end

    it "leaves a call the pattern does not tell to the other rules" do
      expander = Wp2txt::TemplateExpander.new(lang: "xx", preserve_unknown: true)
      expect(expander.expand("a {{Height|29|4|2000}} b")).to eq("a {{Height|29|4|2000}} b")
    end

    it "gives the cleaner the arguments as expanded" do
      expect(Wp2txt::TemplateExpander.new(lang: "xx", preserve_unknown: true).expand("{{Height|{{Known|29}}|x}}"))
        .to eq("{{Height|29|x}}")
    end

    it "gives the other rules the arguments as expanded" do
      expect(Wp2txt::TemplateExpander.new(lang: "xx").expand("{{Start date|{{Known|2000}}|5|3}}")).to eq("May 3, 2000")
    end

    it "uses its own handlers when the edition is not known" do
      expect(Wp2txt::TemplateExpander.new.expand("{{lang-de|Wort}}")).to eq("German: Wort")
    end
  end
end
