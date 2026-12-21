xquery version "3.1";
declare namespace ead = "urn:isbn:1-931666-22-9";
declare namespace serialize = "http://www.w3.org/2010/xslt-xquery-serialization";
declare namespace saxon="http://saxon.sf.net/";
declare option serialize:item-separator "&#xa;";
declare option saxon:output "omit-xml-declaration=yes";

declare variable $EAD as document-node()+ := collection("/Users/heberleinr/Documents/libsvn/eads/cotsen?recurse=yes;select=*.xml");

let $nodes := $EAD//dao//(*|@*)[not(.='')]
let $names := 
	for $node in $nodes 
	return 
		(
		if ($node instance of element()) then "element"
		else if ($node instance of attribute()) then "attribute"
		else ""
		) || " " || $node/../name() ||"/" || $node/name()

return distinct-values($names)



