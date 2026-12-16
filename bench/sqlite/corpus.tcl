# Extract literal braced SQL arguments without evaluating test code. Keep
# multi-statement scripts (including CREATE TRIGGER bodies) intact.
fconfigure stdout -translation binary
set pattern {\m(?:do_(?:catchsql|execsql|eqp)_test\s+\S+|(?:catch|exec)sql|db\s+eval)\s+\{}
foreach path [lsort [glob -directory [lindex $argv 0] *.test]] {
    set file [open $path rb]
    set text [read $file]
    close $file
    foreach span [regexp -all -inline -indices $pattern $text] {
        set open [lindex $span 1]
        set end $open
        while {1} {
            set end [string first \} $text [expr {$end+1}]]
            if {$end < 0} break
            if {![info complete [string range $text $open $end]]} continue
            set sql [string range $text [expr {$open+1}] [expr {$end-1}]]
            if {[string first \0 $sql] < 0} {puts -nonewline "$sql\0"}
            break
        }
    }
}
