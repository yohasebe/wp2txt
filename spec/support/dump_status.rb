# frozen_string_literal: true

require "json"
require "digest"

# A dumpstatus.json as Wikimedia publishes it for one dump date, describing
# the multistream index and dump file (size and SHA-1).
module DumpStatusFixture
  def dump_status_json(lang, date, index: "index", dump: "dump", status: "done")
    prefix = "#{lang}wiki-#{date}-pages-articles-multistream"
    file = lambda do |name, content|
      { name => { "size" => content.bytesize, "url" => "/#{lang}wiki/#{date}/#{name}",
                  "md5" => Digest::MD5.hexdigest(content), "sha1" => Digest::SHA1.hexdigest(content) } }
    end
    JSON.generate(
      "jobs" => {
        "articlesmultistreamdumprecombine" => {
          "status" => status,
          "files" => file.("#{prefix}-index.txt.bz2", index).merge(file.("#{prefix}.xml.bz2", dump))
        }
      },
      "version" => "0.8"
    )
  end

  # Answer every dumpstatus.json request with a finished status for the
  # language and date in its URL
  def stub_dump_status(index: "index", dump: "dump")
    stub_request(:get, %r{dumps\.wikimedia\.org/\w+wiki/\d{8}/dumpstatus\.json}).to_return do |request|
      lang, date = request.uri.path.match(%r{/(\w+)wiki/(\d{8})/})&.captures
      { status: 200, body: dump_status_json(lang, date, index: index, dump: dump) }
    end
  end
end
