# frozen_string_literal: true

require 'json'
require 'uri'
require_relative 'lookup_cache'
require_relative 'lc_names'

module WikidataLookup
  ENDPOINT = 'https://query.wikidata.org/sparql'
  BATCH_SIZE = 150

  module_function

  def by_viaf(viaf_ids)
    values = viaf_ids.map { |id| "\"#{id}\"" }.join(' ')
    query = 'SELECT ?viaf ?item ?lccn ?isni WHERE { ' \
            "VALUES ?viaf { #{values} } ?item wdt:P214 ?viaf . " \
            'OPTIONAL { ?item wdt:P244 ?lccn } OPTIONAL { ?item wdt:P213 ?isni } }'
    res = Http.get("#{ENDPOINT}?format=json&query=#{URI.encode_www_form_component(query)}",
                   accept: 'application/sparql-results+json')
    raise "HTTP #{res.code}" unless res.code == '200'

    parse(JSON.parse(res.body), viaf_ids)
  end

  def by_lccn(lccns)
    values = lccns.map { |id| "\"#{id}\"" }.join(' ')
    query = 'SELECT ?lccn ?item ?description (MIN(?b) AS ?birth) (MIN(?d) AS ?death) ' \
            '(GROUP_CONCAT(DISTINCT ?occupationLabel; separator="|") AS ?occupations) ' \
            '(GROUP_CONCAT(DISTINCT ?employerLabel; separator="|") AS ?employers) ' \
            '(GROUP_CONCAT(DISTINCT ?schoolLabel; separator="|") AS ?schools) ' \
            '(GROUP_CONCAT(DISTINCT ?countryLabel; separator="|") AS ?countries) WHERE { ' \
            "VALUES ?lccn { #{values} } ?item wdt:P244 ?lccn . " \
            'OPTIONAL { ?item schema:description ?description FILTER(LANG(?description) = "en") } ' \
            'OPTIONAL { ?item wdt:P569 ?b } OPTIONAL { ?item wdt:P570 ?d } ' \
            'OPTIONAL { ?item wdt:P106 ?o . ?o rdfs:label ?occupationLabel FILTER(LANG(?occupationLabel) = "en") } ' \
            'OPTIONAL { ?item wdt:P108 ?e . ?e rdfs:label ?employerLabel FILTER(LANG(?employerLabel) = "en") } ' \
            'OPTIONAL { ?item wdt:P69 ?s . ?s rdfs:label ?schoolLabel FILTER(LANG(?schoolLabel) = "en") } ' \
            'OPTIONAL { ?item wdt:P27 ?c . ?c rdfs:label ?countryLabel FILTER(LANG(?countryLabel) = "en") } ' \
            '} GROUP BY ?lccn ?item ?description'
    res = Http.get("#{ENDPOINT}?format=json&query=#{URI.encode_www_form_component(query)}",
                   accept: 'application/sparql-results+json')
    raise "HTTP #{res.code}" unless res.code == '200'

    out = lccns.to_h { |id| [id, nil] }
    Array(JSON.parse(res.body).dig('results', 'bindings')).each do |b|
      value = ->(key) { b.dig(key, 'value').to_s }
      list = ->(key) { value.call(key).split('|').reject(&:empty?) }
      out[value.call('lccn')] = {
        'wikidata' => value.call('item').split('/').last, 'description' => value.call('description'),
        'birth' => value.call('birth')[0, 10], 'death' => value.call('death')[0, 10],
        'occupations' => list.call('occupations'), 'employers' => list.call('employers'),
        'schools' => list.call('schools'), 'countries' => list.call('countries')
      }.reject { |_, v| v.empty? }
    end
    out
  end

  def parse(json, viaf_ids)
    out = viaf_ids.to_h { |id| [id, nil] }
    Array(json.dig('results', 'bindings')).each do |binding|
      viaf = binding.dig('viaf', 'value')
      entry = (out[viaf] ||= { 'wikidata' => [], 'lc' => [], 'isni' => [] })
      entry['wikidata'] |= [binding.dig('item', 'value').to_s.split('/').last]
      lccn = LcNames.lccn(binding.dig('lccn', 'value'))
      entry['lc'] |= [lccn] if lccn
      isni = binding.dig('isni', 'value').to_s.delete(' ')
      entry['isni'] |= [isni] unless isni.empty?
    end
    out
  end
end
