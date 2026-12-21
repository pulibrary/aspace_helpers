# frozen_string_literal: true

require 'json'
require_relative 'lookup_cache'
require_relative 'lc_names'

module LcEvidence
  MADS = LcNames::MADS

  module_function

  def fetch(lccn)
    res = Http.get("https://id.loc.gov/authorities/names/#{lccn}.madsrdf.json", accept: 'application/json')
    return { 'status' => 'not_found' } if res.code == '404'
    raise "HTTP #{res.code}" unless res.code == '200'

    parse(lccn, JSON.parse(res.body))
  end

  def parse(lccn, graph)
    nodes = Array(graph).to_h { |n| [n['@id'], n] }
    main = nodes[LcNames.uri(lccn)] || {}
    rwo = nodes["http://id.loc.gov/rwo/agents/#{lccn}"] || {}
    values = ->(node, prop) { Array(node["#{MADS}#{prop}"]).filter_map { |v| v['@value'] || v['@id'] } }
    labels = ->(ids) { ids.filter_map { |id| node_label(nodes[id]) || (id.start_with?('http') ? id : nil) } }
    {
      'status' => 'found',
      'label' => values.call(main, 'authoritativeLabel').first,
      'sources' => values.call(main, 'hasSource').filter_map do |id|
        src = nodes[id] || {}
        [values.call(src, 'citationSource').first, values.call(src, 'citationNote').first].compact.join(' ').then { |t| t.strip.empty? ? nil : t }
      end,
      'variants' => values.call(main, 'hasVariant').filter_map { |id| values.call(nodes[id] || {}, 'variantLabel').first },
      'birth' => labels.call(values.call(rwo, 'birthDate')),
      'death' => labels.call(values.call(rwo, 'deathDate')),
      'birth_place' => labels.call(values.call(rwo, 'birthPlace')),
      'occupations' => labels.call(values.call(rwo, 'occupation')),
      'fields' => labels.call(values.call(rwo, 'fieldOfActivity')),
      'locales' => labels.call(values.call(rwo, 'associatedLocale')),
      'affiliations' => labels.call(values.call(rwo, 'hasAffiliation'))
    }
  end

  def node_label(node)
    return nil unless node

    %w[authoritativeLabel label].each do |prop|
      value = Array(node["#{MADS}#{prop}"]).first
      return value['@value'] if value.is_a?(Hash) && value['@value']
    end
    value = Array(node['http://www.w3.org/2000/01/rdf-schema#label']).first
    value.is_a?(Hash) ? value['@value'] : nil
  end
end
