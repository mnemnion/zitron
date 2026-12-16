// Use SQLite's own private tokenizer and the same contextual keyword
// decisions as sqlite3RunParser. No database or statement execution.
#include "sqlite3.c"

int next_token(const unsigned char **cursor, int previous, int *kind) {
    const unsigned char *start;
    do {
        start = *cursor;
        if (!*start) return 0;
        *cursor += sqlite3GetToken(start, kind);
    } while (*kind == TK_SPACE || *kind == TK_COMMENT);

    switch (*kind) {
    case TK_WINDOW: *kind = analyzeWindowKeyword(*cursor); break;
    case TK_OVER:   *kind = analyzeOverKeyword(*cursor, previous); break;
    case TK_FILTER: *kind = analyzeFilterKeyword(*cursor, previous); break;
    case TK_ILLEGAL: return -1;
    }
    return (int)(*cursor - start);
}
