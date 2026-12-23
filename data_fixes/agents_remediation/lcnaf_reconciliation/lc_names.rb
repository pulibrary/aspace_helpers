# frozen_string_literal: true

require 'json'
require 'uri'
require_relative 'lookup_cache'

module LcNames
  BASE = 'http://id.loc.gov/authorities/names/'
  LABEL_ENDPOINT = 'https://id.loc.gov/authorities/names/label/'
  MADS = 'http://www.loc.gov/mads/rdf/v1#'
  MARC_KEY = 'http://id.loc.gov/ontologies/bflc/marcKey'
  LCCN = /(?<![a-z])(n[bors]?)\s*(\d{8,10})\b/

  module_function

  def lccn(value)
    m = value.to_s.match(LCCN)
    m && "#{m[1]}#{m[2]}"
  end

  def uri(lccn) = "#{BASE}#{lccn}"

  def fetch_record(lccn)
    res = Http.get("https://id.loc.gov/authorities/names/#{lccn}.madsrdf.json", accept: 'application/json')
    return { 'status' => 'not_found', 'lccn' => lccn } if res.code == '404'
    raise "HTTP #{res.code}" unless res.code == '200'

    parse_record(lccn, JSON.parse(res.body))
  end

  def parse_record(lccn, graph)
    node = Array(graph).find { |n| n['@id'] == uri(lccn) }
    return { 'status' => 'not_found', 'lccn' => lccn } unless node

    values = ->(prop) { Array(node[prop]).filter_map { |v| v['@value'] || v['@id'] } }
    types = Array(node['@type']).map { |t| t.split('#').last }
    {
      'status' => 'found',
      'lccn' => lccn,
      'uri' => uri(lccn),
      'label' => values.call("#{MADS}authoritativeLabel").first || values.call("#{MADS}variantLabel").first,
      'marc_key' => values.call(MARC_KEY).then { |keys| keys.find { |k| k.start_with?('1') } || keys.first },
      'deprecated' => types.include?('DeprecatedAuthority'),
      'name_title' => types.include?('NameTitle') || types.include?('Title'),
      'undifferentiated' => values.call("#{MADS}isMemberOfMADSCollection").any? { |c| c.match?(/ndifferentiated/i) },
      'use_instead' => values.call("#{MADS}useInstead").filter_map { |u| lccn(u) }.uniq,
      'isni' => values.call("#{MADS}identifiesRWO").filter_map { |u| u[%r{isni\.org/isni/(\w{16})}, 1] }.uniq,
      'wikidata' => values.call("#{MADS}hasCloseExternalAuthority").filter_map { |u| u[%r{wikidata\.org/entity/(Q\d+)}, 1] }.uniq
    }
  end

  def label_lookup(label)
    res = Http.head(LABEL_ENDPOINT + Http.encode_path_segment(label))
    return nil unless res.code == '302'

    pref = decode(res['x-preflabel'])
    found = lccn(res['x-uri'] || res['location'])
    return nil unless found && pref && squish(pref) == squish(label)

    { 'lccn' => found, 'label' => pref }
  end

  def marc_tag(record) = record && record['marc_key'].to_s[0, 3]

  def family?(record) = record && record['marc_key'].to_s.start_with?('1003')

  def decode(value)
    return nil if value.to_s.empty?

    URI::DEFAULT_PARSER.unescape(value).dup.force_encoding(Encoding::UTF_8).unicode_normalize(:nfc)
  rescue StandardError
    nil
  end

  def squish(text) = text.to_s.unicode_normalize(:nfc).gsub(/[[:space:]]+/, ' ').strip
end
