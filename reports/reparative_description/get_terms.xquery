xquery version "3.0";
declare namespace ead = "urn:isbn:1-931666-22-9";

declare copy-namespaces preserve, inherit;
import module namespace functx = "http://www.functx.com"
at "http://www.xqueryfunctions.com/xq/functx-1.0-doc-2007-01.xq";

declare variable $eads as document-node()* := (
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C0063.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C0140.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C0290.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C0867.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1177.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1197.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1253.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1396.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1407.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1412.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1436.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1446.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1447.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1452.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1454.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1510.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1539.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1549.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1558.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1646.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1662.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1663.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1771.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/C1778.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC009.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC010.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC011.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC012.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC017.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC024.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC032.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC033.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC034.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC041.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC042.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC053.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC054.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC055.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC056.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC058.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC064.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC092.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC116.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC124.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC125.EAD.xml"),
doc("file:///Users/heberleinr/Documents/libsvn/eads/mss/WC126.EAD.xml")
);

let $terms := ("altar", "cemetery", "ceremony", "chants", "church", "dance", "design", "funerary", "hospital", "kiva", "lodge", "mask", "medicine man", "object", "paint", "pottery", "prayer", "rite", "ritual", "sacred", "shrine", "site", "song", "symbol", "village", "witchcraft")
for $ead in $eads
return
  for $term in $terms
  let $matches := $ead//*[not(self::unitid and not(self::userestrict))]/text()[matches(., $term, 'i')]
  return
    for $match in $matches
    let $unittitle := 
      if ($match/ancestor::c[1])
      then $match/ancestor::c[1]/did/unittitle/text()
      else $match/ancestor::archdesc/did/unittitle/text()
    let $cid := 
      if ($match/ancestor::c[1])
      then $match/ancestor::c[1]/@id
      else ""
    let $field_name := 
      if ($match/../name() = "p")
      then $match/../../name()
      else $match/../name()
    let $eadid := $match/ancestor::ead//eadid/text()
    
    return 
    normalize-space(
    $eadid || '^' || 
    $unittitle || '^' || 
    $cid || '^' || 
    $term || '^' || 
    $field_name || '^' ||
    $match) || codepoints-to-string(10) 