# frozen_string_literal: true

module Wp2txt
  # The <siteinfo> of a dump: which wiki it is, and its namespaces with the
  # case rule of each. It sits in the dump's first stream, so it always
  # matches the version of the articles.
  class SiteInfo
    Namespace = Struct.new(:id, :name, :case_rule)

    # Names MediaWiki accepts for core namespaces on every wiki, whatever the
    # local names are
    CANONICAL_NAMES = {
      -2 => "Media", -1 => "Special", 1 => "Talk", 2 => "User", 3 => "User talk",
      4 => "Project", 5 => "Project talk", 6 => "File", 7 => "File talk",
      8 => "MediaWiki", 9 => "MediaWiki talk", 10 => "Template", 11 => "Template talk",
      12 => "Help", 13 => "Help talk", 14 => "Category", 15 => "Category talk",
      828 => "Module", 829 => "Module talk"
    }.freeze
    CORE_ALIASES = { "Image" => 6, "Image talk" => 7 }.freeze

    # Namespaces whose pages are not in a dump of articles
    VIRTUAL_NAMESPACES = [-2, -1].freeze

    attr_reader :dbname, :namespaces

    # @param xml [String] text holding a <siteinfo> element
    def self.parse(xml)
      siteinfo = xml[%r{<siteinfo\b[^>]*>(.*?)</siteinfo>}m, 1].to_s
      default_case = siteinfo[%r{<case>\s*([\w-]+)\s*</case>}, 1] || "first-letter"
      namespaces = siteinfo.scan(%r{<namespace\b([^>]*?)(?:/>|>(.*?)</namespace>)}m).map do |attrs, name|
        id = attrs[/\bkey="(-?\d+)"/, 1].to_i
        Namespace.new(id, unescape(name.to_s.strip), attrs[/\bcase="([\w-]+)"/, 1] || default_case)
      end
      new(dbname: siteinfo[%r{<dbname>\s*(\S+?)\s*</dbname>}, 1], case_rule: default_case, namespaces: namespaces)
    end

    def self.unescape(text)
      text.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&quot;", '"').gsub("&#039;", "'").gsub("&amp;", "&")
    end
    private_class_method :unescape

    def initialize(dbname:, case_rule:, namespaces:)
      @dbname = dbname
      @case_rule = case_rule
      @namespaces = namespaces
      @by_id = namespaces.to_h { |ns| [ns.id, ns] }
      @by_prefix = {}
      namespaces.each { |ns| @by_prefix[ns.name.downcase] = ns unless ns.name.empty? }
      CANONICAL_NAMES.each do |id, name|
        @by_prefix[name.downcase] ||= @by_id[id] || Namespace.new(id, name, @case_rule)
      end
      CORE_ALIASES.each do |name, id|
        @by_prefix[name.downcase] ||= @by_prefix[CANONICAL_NAMES.fetch(id).downcase]
      end
    end

    # Whether the text held a siteinfo with namespaces at all
    def valid?
      !@dbname.nil? && @namespaces.any?
    end

    # Case rule of a namespace (of the main namespace by default)
    def case_rule(namespace_id = 0)
      @by_id[namespace_id]&.case_rule || @case_rule
    end

    # The namespace a title prefix names, if any
    # @param prefix [String] the text before the first colon, normalized
    def namespace_for(prefix)
      @by_prefix[prefix.downcase]
    end
  end

  # Normalizes titles the way MediaWiki does before looking them up: spaces
  # for underscores, runs of spaces collapsed, Unicode NFC, a namespace prefix
  # written in its local name, and an upper-case first letter where the
  # namespace's case rule says so. Ruby's upcase may differ from MediaWiki's
  # for a few characters; callers keep the original title as well.
  class TitleNormalizer
    Title = Struct.new(:text, :namespace_id)

    def initialize(site_info)
      @site = site_info
    end

    # @return [String] the normalized title
    def normalize(title)
      parse(title).text
    end

    # Whether normalizing the title upper-cases a non-ASCII first letter,
    # where Ruby's mapping may not be MediaWiki's
    def uncertain_case?(title)
      text = title.to_s.unicode_normalize(:nfc).tr("_", " ").strip.delete_prefix(":").strip
      prefix, rest = text.split(":", 2)
      ns = rest && @site.namespace_for(prefix.strip)
      text = rest.strip if ns && !ns.id.zero?
      first = text[0].to_s
      !first.ascii_only? && first.upcase != first
    end

    # @return [Title] the normalized title and its namespace
    def parse(title)
      text = title.to_s.unicode_normalize(:nfc).tr("_", " ").gsub(/[[:space:]]+/, " ").strip
      text = text.delete_prefix(":").strip
      prefix, rest = text.split(":", 2)
      if rest && (ns = @site.namespace_for(prefix.strip)) && !ns.id.zero?
        name = ns.name.empty? ? SiteInfo::CANONICAL_NAMES.fetch(ns.id, prefix.strip) : ns.name
        return Title.new("#{name}:#{apply_case(rest.strip, ns.case_rule)}", ns.id)
      end

      Title.new(apply_case(text, @site.case_rule(0)), 0)
    end

    private

    def apply_case(text, rule)
      return text if text.empty? || rule == "case-sensitive"

      text[0].upcase + text[1..]
    end
  end
end
