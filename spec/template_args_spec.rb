# frozen_string_literal: true

require "spec_helper"
require "wp2txt/template_args"
require "wp2txt/dump_snapshot"

RSpec.describe Wp2txt::TemplateArgs do
  def args(*parts)
    described_class.parse(parts)
  end

  it "numbers the unnamed arguments from 1" do
    expect(args("de", "Wort").positional).to eq(%w[de Wort])
  end

  it "takes explicit numbers as the numbered arguments they name" do
    expect(args("1=de", "2=Wort").positional).to eq(%w[de Wort])
  end

  it "lets a later argument replace an earlier one of the same number" do
    expect(args("1=a", "b")[1]).to eq("b")
    expect(args("a", "1=b")[1]).to eq("b")
  end

  it "keeps names in any script and their case" do
    a = args("表示=語", "Title=One", "title=Two")
    expect(a["表示"]).to eq("語")
    expect(a["Title"]).to eq("One")
    expect(a["title"]).to eq("Two")
    expect(a.positional).to be_empty
  end

  it "does not split at an equals sign inside nested markup" do
    a = args("[[a|b=c]]", "{{x|y=z}}")
    expect(a.positional).to eq(["[[a|b=c]]", "{{x|y=z}}"])
  end

  it "tells an empty argument from a missing one" do
    a = args("", "label=")
    expect(a[1]).to eq("")
    expect(a["label"]).to eq("")
    expect(a[2]).to be_nil
    expect(a.key?("label")).to be(true)
  end

  it "keeps unnamed arguments as written and trims named ones" do
    a = args(" X ", " name = v ")
    expect(a[1]).to eq(" X ")
    expect(a["name"]).to eq("v")
    expect(a.to_params[:positional]).to eq(["X"])
  end

  it "splits at an equals sign inside single brackets, as MediaWiki does" do
    expect(args("x[y=z")["x[y"]).to eq("z")
  end

  it "does not make a list as long as a large explicit number" do
    a = args("a", "100000=x")
    expect(a.positional).to eq(["a"])
    expect(a.positional_count).to eq(1)
    expect(a["100000"]).to eq("x")
  end

  it "holds the equals signs a template shows, but not those of a template still to be expanded" do
    expect(described_class.literal_equals("a=b {{x|c=d}} e=f", "#")).to eq("a#b {{x|c=d}} e#f")
    expect(described_class.literal_equals("a=b", nil)).to eq("a=b")
  end

  it "reads a skipped number as empty in the handlers' shape" do
    expect(args("3=c").to_params[:positional]).to eq(["", "", "c"])
  end
end

RSpec.describe "templates in text" do
  let(:renderer) { Object.new.extend(Wp2txt) }

  it "reads {{!}} and {{=}} as the characters they stand for, after splitting arguments" do
    expect(renderer.format_wiki("a {{=}} b, {{lang|ja|x{{=}}y}}, c{{!}}d", expand_templates: true, title: "T"))
      .to eq("a = b, x=y, c|d")
  end

  it "leaves characters of the input that look like its own placeholders as they are" do
    expect(renderer.format_wiki("A\u{E0A1}B\u{E0A2}C", expand_templates: true, title: "T")).to eq("A\u{E0A1}B\u{E0A2}C")
  end

  it "does not take noncharacters in the input for its own placeholders" do
    expect(renderer.format_wiki("A\u{FDD0}B\u{FDD1}C", expand_templates: true, title: "T")).to eq("A\u{FFFD}B\u{FFFD}C")
  end

  it "does not take character references to noncharacters for its own placeholders" do
    expect(renderer.format_wiki("A&#xFDD0;B&#64977;C", expand_templates: true, title: "T")).to eq("A\u{FFFD}B\u{FFFD}C")
  end

  it "keeps an equals sign that a template, function, or page name shows inside another template" do
    config = { expand_templates: true, title: "A=B" }
    expect(renderer.format_wiki("x{{Unknown template|{{PAGENAME}}}}y", config)).to eq("xA=By")
    expect(renderer.format_wiki("x{{Unknown template|{{#if:1|C=D|E}}}}y", config)).to eq("xC=Dy")
    expect(renderer.format_wiki("x{{Unknown template|{{uc:c=d}}}}y", config)).to eq("xC=Dy")
    expect(renderer.format_wiki("x{{Unknown template|{{plural:1|C=D|E}}}}y", config)).to eq("xC=Dy")
  end

  it "keeps an equals sign a page name shows in a branch that a function chooses" do
    config = { expand_templates: true, title: "A=B" }
    expect(renderer.format_wiki("x{{#if:1|{{Unknown template|{{PAGENAME}}}}|C}}y", config)).to eq("xA=By")
    expect(renderer.format_wiki("x{{#switch:z|z={{Unknown template|{{PAGENAME}}}}}}y", config)).to eq("xA=By")
  end

  it "compares and encodes a page name with its equals sign as written" do
    config = { expand_templates: true, title: "A=B" }
    expect(renderer.format_wiki("{{#ifeq:{{PAGENAME}}|A=B|yes|no}}", config)).to eq("yes")
    expect(renderer.format_wiki("{{#switch:{{PAGENAME}}|A=B|x=no|#default=yes}}", config)).to eq("yes")
    expect(renderer.format_wiki("{{urlencode:{{PAGENAME}}}}", config)).to eq("A%3DB")
  end

  it "reads the arguments of a template left inside another as that template's own" do
    config = { expand_templates: true, title: "T" }
    expect(renderer.format_wiki("{{lang|en|{{Unknown template|mode=quiet|answer}}}}", config)).to eq("answer")
  end

  it "counts ages from the dump's date, not from the day of the run" do
    config = { expand_templates: true, title: "T", dump_date: Time.utc(2026, 11, 1) }
    expect(renderer.format_wiki("{{age|2000|1|1}}", config)).to eq("26")
  end
end

RSpec.describe Wp2txt::DumpSnapshot do
  it "reads the wiki and the date from a Wikimedia dump file's name" do
    expect(described_class.name_info("/x/jawiki-20261101-pages-articles-multistream.xml.bz2")).to eq(%w[ja 20261101])
    expect(described_class.name_info("zh_yuewiki-20261101-pages-articles.xml.bz2")).to eq(%w[zh-yue 20261101])
    expect(described_class.name_info("articles.xml")).to be_nil
    expect(described_class.time_of("20261101")).to eq(Time.utc(2026, 11, 1))
  end
end
