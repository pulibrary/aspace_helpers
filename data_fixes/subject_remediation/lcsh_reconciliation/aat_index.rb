# frozen_string_literal: true

require_relative 'subject_normalizer'

# Builds a lookup index over the Getty Art & Architecture Thesaurus, from the bulk
# dump at http://aatdownloads.getty.edu/VocabData/explicit.zip (ODC-By licensed).
#
# Why bulk rather than the SPARQL endpoint: exact-label matching against
# vocab.getty.edu works but costs ~3.7s per lookup, and the fast Lucene index
# (luc:term) is unusable here -- it ranks by relevance and truncates, so "photographs"
# comes back a miss. 1,837 unresolved segments would have meant ~2 hours per run.
# The dump makes it exact, offline and instant, like LCSH.
#
# AAT models labels indirectly, so this takes three passes over two files:
#
#   concept  xl:prefLabel | xl:altLabel  ->  term node
#   term node  xl:literalForm  "photographs"@en
#   concept  gvp:parentStringAbbrev  "... Objects Facet"     (the facet)
#
# The facet is what makes AAT usable for typing. AAT is not a genre vocabulary --
# only the Objects facet behaves that way. "Theory" (300055880) is an Associated
# Concept and is topical, not genre_form; typing every AAT hit as genre_form would
# repeat the mistake made with LCNAF and geographic.
module AatIndex
  XL = 'http://www.w3.org/2008/05/skos-xl#'
  GVP = 'http://vocab.getty.edu/ontology#'
  PREF_LABEL = "#{XL}prefLabel".freeze
  ALT_LABEL = "#{XL}altLabel".freeze
  LITERAL_FORM = "#{XL}literalForm".freeze
  PARENT_STRING = "#{GVP}parentStringAbbrev".freeze

  FACET_TERM_TYPE = {
    'Objects' => 'genre_form',
    'Styles and Periods' => 'style_period',
    'Associated Concepts' => 'topical',
    'Agents' => 'topical',
    'Materials' => 'topical',
    'Activities' => 'topical',
    'Physical Attributes' => 'topical',
    'Brand Names' => 'topical'
  }.freeze

  # Cheap line pre-filters, as in AuthorityIndex -- most of the 4.6M lines are
  # identifiers, display order and part-of-speech that we never read.
  TERMS_PASS_ONE = /literalForm/
  TERMS_PASS_TWO = /prefLabel|altLabel/

  Record = Struct.new(:uri, :label, :facet, :relation, keyword_init: true) do
    def term_type = FACET_TERM_TYPE[facet]
    def preferred? = relation == 'preferred'
  end

  class << self
    # targets: strings we want resolved. Returns { match_key => [Record] }.
    def build(terms_path:, subjects_path:, targets:, obsolete_path: nil, progress: nil)
      target_set = targets.to_a.to_set { |t| SubjectNormalizer.match_key(t) }
      obsolete = load_obsolete(obsolete_path, progress)

      progress&.call('pass 1/3: term labels')
      node_labels = collect_node_labels(terms_path, target_set)

      progress&.call('pass 2/3: concept to term links')
      concept_labels = link_concepts(terms_path, node_labels, obsolete)

      progress&.call('pass 3/3: facets')
      facets = collect_facets(subjects_path, concept_labels.keys.to_set)

      assemble(concept_labels, facets)
    end

    private

    # Obsolete concepts must not validate anything; they are withdrawn terms.
    def load_obsolete(path, progress)
      return Set.new unless path && File.exist?(path)

      ids = Set.new
      File.foreach(path) do |line|
        ids << Regexp.last_match(1) if line =~ %r{<http://vocab\.getty\.edu/aat/(\d+)>}
      end
      progress&.call("#{ids.size} obsolete concepts excluded")
      ids
    end

    # term node id => label, but only for labels we actually want. English only:
    # AAT carries the same concept in dozens of languages and a Dutch or Chinese
    # label matching an English heading would be a false positive.
    def collect_node_labels(path, target_set)
      labels = {}
      each_triple(path, TERMS_PASS_ONE) do |subject, predicate, object, literal, lang|
        next unless literal && predicate == LITERAL_FORM && lang == 'en'

        key = SubjectNormalizer.match_key(object)
        labels[subject] = object if target_set.include?(key)
      end
      labels
    end

    # concept id => [[label, relation]]
    def link_concepts(path, node_labels, obsolete)
      found = Hash.new { |h, k| h[k] = [] }
      each_triple(path, TERMS_PASS_TWO) do |subject, predicate, object, literal, _lang|
        next if literal
        next unless [PREF_LABEL, ALT_LABEL].include?(predicate)

        label = node_labels[object]
        next if label.nil? || obsolete.include?(subject)

        found[subject] << [label, predicate == PREF_LABEL ? 'preferred' : 'variant']
      end
      found
    end

    def collect_facets(path, wanted)
      facets = {}
      each_triple(path, /parentStringAbbrev/) do |subject, predicate, object, literal, _lang|
        next unless literal && predicate == PARENT_STRING && wanted.include?(subject)

        # [A-Za-z ]+ is greedy across the space before the facet name, so strip:
        # "..., visual works (works), ... Objects Facet" captures " Objects".
        facets[subject] = Regexp.last_match(1).strip if object =~ /([A-Za-z ]+) Facet\z/
      end
      facets
    end

    def assemble(concept_labels, facets)
      index = Hash.new { |h, k| h[k] = [] }
      concept_labels.each do |id, pairs|
        pairs.uniq.each do |label, relation|
          index[SubjectNormalizer.match_key(label)] << Record.new(
            uri: "http://vocab.getty.edu/aat/#{id}",
            label: label, facet: facets[id], relation: relation
          )
        end
      end
      # A preferred label is better evidence than a variant.
      index.each_value { |records| records.sort_by! { |r| r.preferred? ? 0 : 1 } }
      index
    end

    # Streams N-Triples, yielding subject id, predicate, object, literal?, language.
    # AAT uses real URIs rather than blank nodes, so subjects reduce to bare numbers
    # (concepts) or term-node ids.
    def each_triple(path, prefilter)
      File.foreach(path) do |raw|
        line = raw.force_encoding(Encoding::UTF_8)
        next unless prefilter.match?(line)
        next unless (m = line.match(/\A<([^>]+)> <([^>]+)> (.+) \.\s*\z/))

        object = m[3]
        if object.start_with?('"')
          text = object[/\A"((?:[^"\\]|\\.)*)"/, 1].to_s.gsub('\\"', '"')
          yield strip(m[1]), m[2], text, true, object[/@([\w-]+)\s*\z/, 1]
        else
          yield strip(m[1]), m[2], strip(object[1..-2].to_s), false, nil
        end
      end
    end

    # "http://vocab.getty.edu/aat/300046300"      => "300046300"
    # "http://vocab.getty.edu/aat/term/1000046300-en" => "term/1000046300-en"
    def strip(uri)
      uri.sub(%r{\Ahttp://vocab\.getty\.edu/aat/}, '')
    end
  end
end
