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
