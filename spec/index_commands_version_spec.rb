# frozen_string_literal: true

require "spec_helper"
require "wp2txt/cli_ui"
require "wp2txt/index_commands"
require "wp2txt/cli"

RSpec.describe Wp2txt::IndexCommands do
  let(:app) { Object.new.extend(Wp2txt::CliUI, Wp2txt::IndexCommands) }

  it "chooses the dump version for --lang the way the extraction modes do" do
    allow(Wp2txt::CLI).to receive(:config).and_return(double(dump_expiry_days: 30))
    expect(Wp2txt::DumpManager).to receive(:new)
      .with("ja", cache_dir: "/cache", dump_expiry_days: 30, dump_date: "20260101", update: true)
    app.send(:dump_manager, lang: "ja", cache_dir: "/cache", dump_date: "20260101", update_cache: true)
  end
end
