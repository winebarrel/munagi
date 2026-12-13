/*
 * Parse a Schemafile with prism and serialize the subset of the AST that
 * munagi understands as line-oriented text. Each node is one line:
 *
 *   C name line has_recv argc has_block start length
 *                                         call (then recv, args, block);
 *                                         start and length give its source
 *                                         in bytes, heredoc bodies included
 *   B n                                   statement list of n nodes
 *   S text / Y text                       string / symbol (\\ and \n escaped)
 *   I text / F text                       integer / float source text
 *   K true|false|nil                      keyword literal
 *   A n / H n                             array of n / hash of n pairs
 *   L                                     lambda (then its single body node)
 *   V name                                local variable read
 *   E type line                           unsupported node
 *   X line message                        syntax error (whole result)
 */
#include <prism.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  char *buf;
  size_t len, cap;
} sb_t;

static void sb_put(sb_t *b, const char *s, size_t n) {
  if (b->len + n + 1 > b->cap) {
    b->cap = (b->len + n + 1) * 2;
    b->buf = realloc(b->buf, b->cap);
  }
  memcpy(b->buf + b->len, s, n);
  b->len += n;
  b->buf[b->len] = 0;
}

static void sb_puts(sb_t *b, const char *s) { sb_put(b, s, strlen(s)); }

static void sb_esc(sb_t *b, const uint8_t *s, size_t n) {
  for (size_t i = 0; i < n; i++) {
    if (s[i] == '\\')
      sb_puts(b, "\\\\");
    else if (s[i] == '\n')
      sb_puts(b, "\\n");
    else
      sb_put(b, (const char *)s + i, 1);
  }
}

static int line_of(pm_parser_t *p, const uint8_t *pos) {
  return pm_newline_list_line(&p->newline_list, pos, p->start_line);
}

static void error_node(pm_parser_t *p, sb_t *b, const char *what, const pm_node_t *n) {
  char tmp[160];
  snprintf(tmp, sizeof tmp, "E %s %d\n", what, line_of(p, n->location.start));
  sb_puts(b, tmp);
}

static void walk(pm_parser_t *p, sb_t *b, const pm_node_t *n);

/* A heredoc's body follows the line it starts on, outside the location of
 * the call that takes it: the end of a node is the furthest of its own and
 * that of the strings in it. */
static bool furthest_end(const pm_node_t *n, void *data) {
  const uint8_t **end = (const uint8_t **)data;
  const uint8_t *e = n->location.end;
  switch (PM_NODE_TYPE(n)) {
  case PM_STRING_NODE:
    if (((const pm_string_node_t *)n)->closing_loc.end != NULL) e = ((const pm_string_node_t *)n)->closing_loc.end;
    break;
  case PM_INTERPOLATED_STRING_NODE:
    if (((const pm_interpolated_string_node_t *)n)->closing_loc.end != NULL)
      e = ((const pm_interpolated_string_node_t *)n)->closing_loc.end;
    break;
  case PM_X_STRING_NODE:
    e = ((const pm_x_string_node_t *)n)->closing_loc.end;
    break;
  case PM_INTERPOLATED_X_STRING_NODE:
    e = ((const pm_interpolated_x_string_node_t *)n)->closing_loc.end;
    break;
  default:
    break;
  }
  if (e > *end) *end = e;
  return true;
}

static void walk_list(pm_parser_t *p, sb_t *b, const pm_node_list_t *l) {
  for (size_t i = 0; i < l->size; i++) walk(p, b, l->nodes[i]);
}

static void walk_body(pm_parser_t *p, sb_t *b, const pm_node_t *body) {
  char tmp[32];
  if (body == NULL) {
    sb_puts(b, "B 0\n");
    return;
  }
  if (PM_NODE_TYPE(body) != PM_STATEMENTS_NODE) {
    sb_puts(b, "B 1\n");
    error_node(p, b, pm_node_type_to_str(PM_NODE_TYPE(body)), body);
    return;
  }
  const pm_statements_node_t *st = (const pm_statements_node_t *)body;
  snprintf(tmp, sizeof tmp, "B %zu\n", st->body.size);
  sb_puts(b, tmp);
  walk_list(p, b, &st->body);
}

static void walk(pm_parser_t *p, sb_t *b, const pm_node_t *n) {
  char tmp[160];
  switch (PM_NODE_TYPE(n)) {
  case PM_CALL_NODE: {
    const pm_call_node_t *c = (const pm_call_node_t *)n;
    pm_constant_t *nm = pm_constant_pool_id_to_constant(&p->constant_pool, c->name);
    size_t argc = c->arguments ? c->arguments->arguments.size : 0;
    int has_block = c->block != NULL && PM_NODE_TYPE(c->block) == PM_BLOCK_NODE;
    sb_puts(b, "C ");
    sb_put(b, (const char *)nm->start, nm->length);
    const uint8_t *end = n->location.end;
    pm_visit_node(n, furthest_end, &end);
    snprintf(tmp, sizeof tmp, " %d %d %zu %d %td %td\n", line_of(p, n->location.start), c->receiver != NULL, argc, has_block,
             n->location.start - p->start, end - n->location.start);
    sb_puts(b, tmp);
    if (c->receiver) walk(p, b, c->receiver);
    if (c->arguments) walk_list(p, b, &c->arguments->arguments);
    if (has_block) walk_body(p, b, ((const pm_block_node_t *)c->block)->body);
    break;
  }
  case PM_STRING_NODE: {
    const pm_string_t *s = &((const pm_string_node_t *)n)->unescaped;
    sb_puts(b, "S ");
    sb_esc(b, pm_string_source(s), pm_string_length(s));
    sb_puts(b, "\n");
    break;
  }
  case PM_SYMBOL_NODE: {
    const pm_string_t *s = &((const pm_symbol_node_t *)n)->unescaped;
    sb_puts(b, "Y ");
    sb_esc(b, pm_string_source(s), pm_string_length(s));
    sb_puts(b, "\n");
    break;
  }
  case PM_INTEGER_NODE:
  case PM_FLOAT_NODE:
    sb_puts(b, PM_NODE_TYPE(n) == PM_INTEGER_NODE ? "I " : "F ");
    sb_put(b, (const char *)n->location.start, n->location.end - n->location.start);
    sb_puts(b, "\n");
    break;
  case PM_TRUE_NODE:
    sb_puts(b, "K true\n");
    break;
  case PM_FALSE_NODE:
    sb_puts(b, "K false\n");
    break;
  case PM_NIL_NODE:
    sb_puts(b, "K nil\n");
    break;
  case PM_ARRAY_NODE: {
    const pm_node_list_t *l = &((const pm_array_node_t *)n)->elements;
    snprintf(tmp, sizeof tmp, "A %zu\n", l->size);
    sb_puts(b, tmp);
    walk_list(p, b, l);
    break;
  }
  case PM_HASH_NODE:
  case PM_KEYWORD_HASH_NODE: {
    const pm_node_list_t *l = PM_NODE_TYPE(n) == PM_HASH_NODE ? &((const pm_hash_node_t *)n)->elements
                                                               : &((const pm_keyword_hash_node_t *)n)->elements;
    snprintf(tmp, sizeof tmp, "H %zu\n", l->size);
    sb_puts(b, tmp);
    for (size_t i = 0; i < l->size; i++) {
      if (PM_NODE_TYPE(l->nodes[i]) != PM_ASSOC_NODE) {
        error_node(p, b, "splat", l->nodes[i]);
        sb_puts(b, "K nil\n");
        continue;
      }
      const pm_assoc_node_t *a = (const pm_assoc_node_t *)l->nodes[i];
      walk(p, b, a->key);
      walk(p, b, a->value);
    }
    break;
  }
  case PM_LAMBDA_NODE: {
    const pm_lambda_node_t *lm = (const pm_lambda_node_t *)n;
    const pm_statements_node_t *st = (const pm_statements_node_t *)lm->body;
    if (st == NULL || PM_NODE_TYPE(lm->body) != PM_STATEMENTS_NODE || st->body.size != 1) {
      error_node(p, b, "lambda", n);
      break;
    }
    sb_puts(b, "L\n");
    walk(p, b, st->body.nodes[0]);
    break;
  }
  case PM_LOCAL_VARIABLE_READ_NODE: {
    pm_constant_t *nm =
        pm_constant_pool_id_to_constant(&p->constant_pool, ((const pm_local_variable_read_node_t *)n)->name);
    sb_puts(b, "V ");
    sb_put(b, (const char *)nm->start, nm->length);
    sb_puts(b, "\n");
    break;
  }
  default:
    error_node(p, b, pm_node_type_to_str(PM_NODE_TYPE(n)), n);
  }
}

/* The result stays valid until the next call. */
const char *munagi_parse_schemafile(const char *src) {
  static char *last = NULL;
  pm_parser_t parser;
  pm_parser_init(&parser, (const uint8_t *)src, strlen(src), NULL);
  pm_node_t *root = pm_parse(&parser);
  sb_t b = {0};
  sb_puts(&b, "");

  if (parser.error_list.size > 0) {
    pm_diagnostic_t *d = (pm_diagnostic_t *)parser.error_list.head;
    char tmp[64];
    snprintf(tmp, sizeof tmp, "X %d ", line_of(&parser, d->location.start));
    sb_puts(&b, tmp);
    sb_puts(&b, d->message);
    sb_puts(&b, "\n");
  } else {
    walk_body(&parser, &b, (const pm_node_t *)((const pm_program_node_t *)root)->statements);
  }

  pm_node_destroy(&parser, root);
  pm_parser_free(&parser);
  free(last);
  last = b.buf;
  return last;
}
