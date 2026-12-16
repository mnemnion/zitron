# Input is SQLite's parse.y after lemon -E. Keep the declarations in place
# because first occurrence determines token numbering.
puts {%include {
%ifdef DEFER_HASH
const Sink = @import("root").Sink(true);
%else
const Sink = @import("root").Sink(false);
%endif
pub const zitron_no_error_recovery = true;
}
%token_type u64
%default_type u64
%extra_context { sink: *Sink }
%syntax_error { return error.InvalidSql; }
%parse_accept { sink.accepted = true; }
}
set src [read stdin]
regsub -all {/\*.*?\*/} $src { } src
regsub -all {//[^\n]*} $src {} src
set rules 0
set actions 0
# Match a declaration or production, its optional precedence, and the
# opening of any action. Only the capture names survive the translation.
set pattern {(?wx)
    ^[ \t]* (
        %(?:token|token_class|left|right|nonassoc|fallback|wildcard)\s+[^.]+\.
      | \w+(?:\(\w+\))?\s*::=[^.]*\.
    )
    (\s*\[\w+\])?
    (\s*\{(?:NEVER-REDUCE)?)?
}
foreach {match rule prec code} [regexp -all -inline $pattern $src] {
    regsub -all {\s+} [string trim "$rule$prec"] " " rule
    if {[string match %* $rule]} {
        puts $rule
        continue
    }
    incr rules
    if {$code eq "" || [string match *NEVER-REDUCE $code]} {
        puts $rule
        continue
    }
    incr actions
    if {![regexp {^(\w+)(?:\((\w+)\))? ::= (.*)$} $rule -> name out rhs]} {
        error "unexpected production $rule"
    }
    if {$out eq ""} {set out _}
    set args [list $rules]
    foreach {capture label} [regexp -all -inline {\((\w+)\)} $rhs] {
        lappend args $label
    }
    if {$name in {scanpt scantok}} {lappend args yyLookaheadToken}
    puts "$rule { $out = try sink.reduce(&.{ [join $args {, }] }); }"
}
puts stderr "$rules rules, $actions actions"
