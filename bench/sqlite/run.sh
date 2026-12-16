#!/bin/sh
# From the Zitron checkout, run bench/sqlite/run.sh /path/to/sqlite-src [baseline]
# Requires Zig, Tcl, a C compiler and the SQLite source tree (including test/).
set -eu
src=$(cd "${1:?provide the path to a SQLite source tree}" && pwd)
base=${2:-a0d20daaa4d9cee9313469ee7d751abbb2dafe7c}
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/zitron-sqlite.XXXXXX")
echo "Working directory: $work"
echo "SQLite $(cat "$src/VERSION"), Zig $(zig version), baseline $(git rev-parse --short "$base") vs working tree"
mkdir "$work/db"
# Use the same generator for both parsers. Only its embedded template changes.
cp -R build.zig build.zig.zon src template "$work/"
git show "$base:template/ztmpl.zig" > "$work/template/baseline.zig"
cd "$work"
(
    cd db
    "$src/configure" --disable-shared > configure.log
    make -j4 sqlite3.c > build.log
    ./lemon -E parse.y > preprocessed.y
)
cc -O1 -Idb -c "$here/lexer.c" -o lexer.o
tclsh "$here/corpus.tcl" "$src/test" > scripts
tclsh "$here/grammar.tcl" < db/preprocessed.y > grammar.zy

generate() {
    zig build -Dtemplate="template/$2" --prefix "$work/$1"
    "$1/bin/zitron" -q -f "$1.zig" grammar.zy
    "$1/bin/zitron" -q -f "$1"_deferred.zig -D DEFER_HASH grammar.zy
}
generate old baseline.zig
generate new ztmpl.zig

# Check the token ABI and SQLite's exact partition into rules with and
# without actions. Both generators number rules with actions first.
awk '/^#define TK_/ {print substr($2,4),$3}' db/parse.h > sqlite.tokens
sed -n '/^pub const TokenKind = enum/,/^};/s/^    \([A-Z_0-9]*\),/\1/p' new.zig |
    awk '{print $1,NR}' > zitron.tokens
diff -u sqlite.tokens zitron.tokens
sed -n '/^static const char \*const yyRuleName/,/^};/s/.*"\(.*::=.*\)".*/\1/p' db/parse.c > sqlite.rules
sed -n '/^pub const yyRuleName/,/^};/s/.*"\(.*::=.*\)".*/\1/p' new.zig > zitron.rules
diff -u sqlite.rules zitron.rules
test "$(awk '/^#define YYNRULE_WITH_ACTION / {print $3}' db/parse.c)" = \
     "$(awk '/^const YYNRULE_WITH_ACTION / {print int($4)}' new.zig)"
for file in old.zig new.zig old_deferred.zig new_deferred.zig; do
    sed -n '/^pub const TokenKind = enum/,/^pub const Parser = struct/p' "$file" > "$file.tables"
    cmp old.zig.tables "$file.tables"
done

cp "$here/bench.zig" .
zig build-exe -OReleaseFast bench.zig lexer.o -lc
./bench
