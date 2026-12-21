# frozen_string_literal: true

require 'json'
require 'zlib'
require_relative 'subject_normalizer'

# Builds a lookup index over the id.loc.gov MADS/RDF bulk downloads (LCSH + LCGFT).
#
# Why MADS/RDF and not SKOS: only MADS carries bflc:marcKey, which encodes the MARC
# authority tag and therefore tells us the correct ArchivesSpace term_type directly
# rather than by inference. A record for the subdivision "Diaries" carries
# "185  $vDiaries" -- 185 is a form subdivision, i.e. $v, i.e. genre_form. This
# replaces hand-maintained term lists like the 34 hardcoded genre terms in
# fix_subfield_v.rb with LC's own data.
#
# Three ways a heading of ours can match a record, each a different diagnosis:
#
#   authoritativeLabel        -> current authorized form; nothing to do
#   hasVariant                -> a see-reference; authorized form is the record's label
#   hasEarlierEstablishedForm -> an outdated form LC has since changed
#
# The last is how "Illegal aliens" resolves: sh2016000739's authoritativeLabel is now
# "Illegal immigration", and "Illegal aliens" survives only as an earlier form.
#
# The files are ~26M triples but decompress in seconds, so we stream twice rather
# than hold the graph. Memory is kept small by filtering to a caller-supplied set of
# target labels -- we know exactly which strings we care about before we start.
module AuthorityIndex
  MADS = 'http://www.loc.gov/mads/rdf/v1#'
  BFLC_MARC_KEY = 'http://id.loc.gov/ontologies/bflc/marcKey'
  RDF_TYPE = 'http://www.w3.org/1999/02/22-rdf-syntax-ns#type'
  SUBDIVIDE_GEOGRAPHICALLY = 'collection_SubdivideGeographically'

  # MARC authority tag -> ArchivesSpace term_type. This is the whole point of the
  # index; see tools/as_marcao/marc_ao_mapper.rb for the inverse mapping used on export.
  TERM_TYPE_BY_TAG = {
    '150' => 'topical',      # topical heading
    '151' => 'geographic',   # geographic heading
    '155' => 'genre_form',   # genre/form heading (LCGFT)
    '180' => 'topical',      # general subdivision      $x
    '181' => 'geographic',   # geographic subdivision   $z
    '182' => 'temporal',     # chronological subdivision $y
    '185' => 'genre_form'    # form subdivision         $v
  }.freeze

  # Name/title tags: valid authorities, but they belong in an agent record, not a
  # subject. Flagged so classify_headings.rb can route them to the existing
  # subjects2existing_agent.rb workflow.
  NAME_TAGS = %w[100 110 111 130].freeze

  # A heading is "established" (has its own authority record) when its label matches.
  # Subdivision records are the 18X tags.
  SUBDIVISION_TAGS = %w[180 181 182 185].freeze

  # Cheap line pre-filters; see #each_triple.
  PASS_ONE_FILTER = /Label>/
  PASS_TWO_FILTER = /hasVariant|hasEarlierEstablishedForm|authoritativeLabel|marcKey|SubdivideGeographically|DeprecatedAuthority/

  Record = Struct.new(:uri, :label, :marc_tag, :subdivide_geo, :deprecated, keyword_init: true) do
    def term_type = TERM_TYPE_BY_TAG[marc_tag]
    def subdivision? = SUBDIVISION_TAGS.include?(marc_tag)
    def name_authority? = NAME_TAGS.include?(marc_tag)
  end

  class << self
    # targets: a Set/Array of SubjectNormalizer.match_key strings we want resolved.
    # Returns { match_key => [ { record:, relation: } ] }
    def build(paths, targets, progress: nil)
      target_set = targets.to_a.to_set { |t| SubjectNormalizer.match_key(t) }

      bnode_labels = {} # bnode  => label, only for labels we care about
      key_to_uris = Hash.new { |h, k| h[k] = [] } # match_key => [[uri, relation]]

      paths.each do |path|
        pass_one(path, target_set, bnode_labels, key_to_uris, progress)
      end

      records = {}
      paths.each do |path|
        pass_two(path, bnode_labels, key_to_uris, records, progress)
      end

      assemble(key_to_uris, records)
    end

    private

    # Find labels that match a target: directly (authoritativeLabel) or via a blank
    # node (variantLabel), whose owning record we only learn in pass two.
    def pass_one(path, target_set, bnode_labels, key_to_uris, progress)
      progress&.call("pass 1: #{File.basename(path)}")
      each_triple(path, PASS_ONE_FILTER) do |subject, predicate, object, literal|
        case predicate
        when "#{MADS}authoritativeLabel"
          # Blank-node subjects here are the component authorities inside a complex
          # heading's elementList, not records of their own -- they carry no marcKey
          # and no LCCN. Only real URIs are records.
          next unless literal && !blank_node?(subject)

          key = SubjectNormalizer.match_key(object)
          key_to_uris[key] << [subject, 'authorized'] if target_set.include?(key)
        when "#{MADS}variantLabel"
          next unless literal

          key = SubjectNormalizer.match_key(object)
          bnode_labels[subject] = key if target_set.include?(key)
        end
      end
    end

    # Resolve the blank nodes from pass one to their owning records, and collect the
    # record details we need for every URI (label, tag, flags). Storing details for
    # all records rather than only interesting ones keeps this to two passes; the
    # bare LCCN keys make it cheap.
    def pass_two(path, bnode_labels, key_to_uris, records, progress)
      progress&.call("pass 2: #{File.basename(path)}")
      each_triple(path, PASS_TWO_FILTER) do |subject, predicate, object, literal|
        case predicate
        when "#{MADS}hasVariant", "#{MADS}hasEarlierEstablishedForm"
          key = bnode_labels[object]
          next unless key

          relation = predicate.end_with?('hasVariant') ? 'variant' : 'earlier'
          key_to_uris[key] << [subject, relation]
        when "#{MADS}authoritativeLabel"
          (records[subject] ||= {})[:label] = object if literal && !blank_node?(subject)
        when BFLC_MARC_KEY
          # "150  $aIllegal immigration" -- tag is the first three characters;
          # positions 3-4 are indicators, which we do not need.
          (records[subject] ||= {})[:marc_tag] = object[0, 3] if literal
        when "#{MADS}isMemberOfMADSCollection"
          (records[subject] ||= {})[:subdivide_geo] = true if object.end_with?(SUBDIVIDE_GEOGRAPHICALLY)
        when RDF_TYPE
          (records[subject] ||= {})[:deprecated] = true if object == "#{MADS}DeprecatedAuthority"
        end
      end
    end

    def assemble(key_to_uris, records)
      index = {}
      key_to_uris.each do |key, pairs|
        entries = pairs.uniq.filter_map do |uri, relation|
          detail = records[uri]
          next unless detail

          record = Record.new(
            uri: "http://id.loc.gov/authorities/subjects/#{uri}",
            label: detail[:label],
            marc_tag: detail[:marc_tag],
            subdivide_geo: detail.fetch(:subdivide_geo, false),
            deprecated: detail.fetch(:deprecated, false)
          )
          { record: record, relation: relation }
        end
        # Prefer a current authorized match over a see-reference over an old form.
        order = { 'authorized' => 0, 'variant' => 1, 'earlier' => 2 }
        index[key] = entries.sort_by { |e| order.fetch(e[:relation], 9) } unless entries.empty?
      end
      index
    end

    # Streams N-Triples. Yields subject, predicate, object, literal? with URIs and
    # blank nodes reduced to bare identifiers to keep memory down.
    #
    # `prefilter` is a cheap substring test applied before the regex. The bulk of the
    # 26M triples are rdf:first / adminMetadata / hasSource lines we never use, and
    # skipping the match on those is the difference between minutes and seconds.
    def each_triple(path, prefilter = nil)
      Zlib::GzipReader.open(path) do |gz|
        gz.each_line do |raw_line|
          # GzipReader hands back US-ASCII; LC emits raw UTF-8 rather than \u escapes.
          line = raw_line.force_encoding(Encoding::UTF_8)
          next if prefilter && !prefilter.match?(line)
          # <subject> <predicate> object .
          next unless (match = line.match(/\A(\S+) <([^>]+)> (.+) \.\s*\z/))

          subject = strip_node(match[1])
          object_raw = match[3]
          if object_raw.start_with?('"')
            yield subject, match[2], decode_literal(object_raw), true
          else
            yield subject, match[2], strip_node(object_raw), false
          end
        end
      end
    end

    def blank_node?(node)
      node.start_with?('_:')
    end

    # "<http://id.loc.gov/authorities/subjects/sh85050420>" => "sh85050420"
    # "_:nabc123" => "_:nabc123" (blank nodes kept whole; they are already short)
    def strip_node(node)
      return node unless node.start_with?('<')

      uri = node[1..-2]
      uri.start_with?('http://id.loc.gov/authorities/') ? uri.rpartition('/').last : uri
    end

    # Unescapes an N-Triples literal and drops the language tag / datatype.
    def decode_literal(raw)
      body = raw[/\A"((?:[^"\\]|\\.)*)"/, 1].to_s
      body.gsub(/\\(u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}|.)/) do
        esc = Regexp.last_match(1)
        case esc[0]
        when 'u', 'U' then [esc[1..].to_i(16)].pack('U')
        when 'n' then "\n"
        when 't' then "\t"
        when 'r' then "\r"
        else esc
        end
      end
    end
  end
end
