# frozen_string_literal: true

module SubjectStyle
  module_function

  def term_list(terms) = terms.map { |t| [t['term'], t['term_type']] }

  def link_key(link) = [link['ref'], link['role'], link['relator'], term_list(Array(link['terms']))]

  def move_links(record, source, target, terms)
    moved = 0
    kept = []
    record['linked_agents'].each do |link|
      unless link['ref'] == source && link['role'] == 'subject'
        kept << link
        next
      end
      new_terms = terms + Array(link['terms']).map { |t| t.slice('term', 'term_type') }
      replacement = link.except('_resolved', 'terms').merge('ref' => target, 'terms' => new_terms.uniq.map do |t|
        t.merge('jsonmodel_type' => 'term', 'vocabulary' => '/vocabularies/1')
      end)
      kept << replacement unless kept.any? { |k| link_key(k) == link_key(replacement) }
      moved += 1
    end
    record['linked_agents'] = kept
    moved
  end
end
