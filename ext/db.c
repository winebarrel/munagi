/*
 * A small database client over libpq and libmysqlclient. The libraries are
 * loaded with dlopen() when a connection is opened, so the binary does not
 * depend on the client library of a database it does not use.
 *
 * A query result is copied into memory owned by the connection and stays
 * valid until the next query.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  int driver; /* 0: postgresql, 1: mysql */
  void *conn;
  int nrows, nfields;
  char **fnames;
  char **values; /* nrows * nfields, NULL for SQL NULL */
  char error[1024];
} mdb_t;

static char open_error[1024];

/* libpq */
static void *(*pq_connectdb)(const char *);
static int (*pq_status)(const void *);
static char *(*pq_error_message)(const void *);
static void *(*pq_exec)(void *, const char *);
static int (*pq_result_status)(const void *);
static char *(*pq_result_error_message)(const void *);
static int (*pq_ntuples)(const void *);
static int (*pq_nfields)(const void *);
static char *(*pq_fname)(const void *, int);
static char *(*pq_getvalue)(const void *, int, int);
static int (*pq_getisnull)(const void *, int, int);
static void (*pq_clear)(void *);
static void (*pq_finish)(void *);

/* libmysqlclient / MariaDB Connector/C */
static void *(*my_init)(void *);
static void *(*my_real_connect)(void *, const char *, const char *, const char *, const char *, unsigned int,
                                const char *, unsigned long);
static const char *(*my_error)(void *);
static int (*my_real_query)(void *, const char *, unsigned long);
static void *(*my_store_result)(void *);
static unsigned int (*my_field_count)(void *);
static unsigned long long (*my_num_rows)(void *);
static unsigned int (*my_num_fields)(void *);
static void *(*my_fetch_field_direct)(void *, unsigned int);
static char **(*my_fetch_row)(void *);
static unsigned long *(*my_fetch_lengths)(void *);
static void (*my_free_result)(void *);
static void (*my_close)(void *);

static void *load(const char *env, const char *const *names) {
  const char *path = getenv(env);
  if (path != NULL && *path != '\0') {
    void *h = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    if (h == NULL) snprintf(open_error, sizeof open_error, "cannot load %s: %s", path, dlerror());
    return h;
  }
  for (const char *const *n = names; *n != NULL; n++) {
    void *h = dlopen(*n, RTLD_NOW | RTLD_GLOBAL);
    if (h != NULL) return h;
  }
  snprintf(open_error, sizeof open_error, "cannot load %s (set %s to its path)", names[0], env);
  return NULL;
}

#define SYM(lib, var, name)                                                              \
  do {                                                                                   \
    *(void **)(&var) = dlsym(lib, name);                                                 \
    if (var == NULL) {                                                                   \
      snprintf(open_error, sizeof open_error, "symbol %s not found in client library", name); \
      return 0;                                                                          \
    }                                                                                    \
  } while (0)

static int load_libpq(void) {
  static int loaded = 0;
  if (loaded) return 1;
  static const char *const names[] = {
#ifdef __APPLE__
      "libpq.5.dylib", "/opt/homebrew/opt/libpq/lib/libpq.5.dylib", "/usr/local/opt/libpq/lib/libpq.5.dylib",
      "/opt/homebrew/lib/libpq.5.dylib", "/usr/local/lib/libpq.5.dylib",
#else
      "libpq.so.5", "libpq.so",
#endif
      NULL};
  void *lib = load("MUNAGI_LIBPQ", names);
  if (lib == NULL) return 0;
  SYM(lib, pq_connectdb, "PQconnectdb");
  SYM(lib, pq_status, "PQstatus");
  SYM(lib, pq_error_message, "PQerrorMessage");
  SYM(lib, pq_exec, "PQexec");
  SYM(lib, pq_result_status, "PQresultStatus");
  SYM(lib, pq_result_error_message, "PQresultErrorMessage");
  SYM(lib, pq_ntuples, "PQntuples");
  SYM(lib, pq_nfields, "PQnfields");
  SYM(lib, pq_fname, "PQfname");
  SYM(lib, pq_getvalue, "PQgetvalue");
  SYM(lib, pq_getisnull, "PQgetisnull");
  SYM(lib, pq_clear, "PQclear");
  SYM(lib, pq_finish, "PQfinish");
  loaded = 1;
  return 1;
}

static int load_libmysql(void) {
  static int loaded = 0;
  if (loaded) return 1;
  static const char *const names[] = {
#ifdef __APPLE__
      "libmysqlclient.dylib", "/opt/homebrew/opt/mysql-client/lib/libmysqlclient.dylib",
      "/usr/local/opt/mysql-client/lib/libmysqlclient.dylib", "/opt/homebrew/opt/mysql/lib/libmysqlclient.dylib",
      "/opt/homebrew/opt/mariadb-connector-c/lib/mariadb/libmariadb.3.dylib",
#else
      "libmysqlclient.so.24", "libmysqlclient.so.21", "libmysqlclient.so", "libmariadb.so.3",
#endif
      NULL};
  void *lib = load("MUNAGI_LIBMYSQLCLIENT", names);
  if (lib == NULL) return 0;
  SYM(lib, my_init, "mysql_init");
  SYM(lib, my_real_connect, "mysql_real_connect");
  SYM(lib, my_error, "mysql_error");
  SYM(lib, my_real_query, "mysql_real_query");
  SYM(lib, my_store_result, "mysql_store_result");
  SYM(lib, my_field_count, "mysql_field_count");
  SYM(lib, my_num_rows, "mysql_num_rows");
  SYM(lib, my_num_fields, "mysql_num_fields");
  SYM(lib, my_fetch_field_direct, "mysql_fetch_field_direct");
  SYM(lib, my_fetch_row, "mysql_fetch_row");
  SYM(lib, my_fetch_lengths, "mysql_fetch_lengths");
  SYM(lib, my_free_result, "mysql_free_result");
  SYM(lib, my_close, "mysql_close");
  loaded = 1;
  return 1;
}

static char *dupn(const char *s, size_t n) {
  char *d = malloc(n + 1);
  memcpy(d, s, n);
  d[n] = '\0';
  return d;
}

static void clear_result(mdb_t *db) {
  for (int i = 0; i < db->nfields; i++) free(db->fnames[i]);
  for (int i = 0; i < db->nrows * db->nfields; i++) free(db->values[i]);
  free(db->fnames);
  free(db->values);
  db->fnames = NULL;
  db->values = NULL;
  db->nrows = db->nfields = 0;
}

const char *mdb_open_error(void) { return open_error; }

void *mdb_open_pg(const char *conninfo) {
  if (!load_libpq()) return NULL;
  void *conn = pq_connectdb(conninfo);
  if (pq_status(conn) != 0) {
    snprintf(open_error, sizeof open_error, "%s", pq_error_message(conn));
    pq_finish(conn);
    return NULL;
  }
  mdb_t *db = calloc(1, sizeof *db);
  db->driver = 0;
  db->conn = conn;
  return db;
}

/* Empty strings mean "not given". */
void *mdb_open_mysql(const char *host, const char *user, const char *password, const char *database, int port,
                     const char *socket) {
  if (!load_libmysql()) return NULL;
  void *conn = my_init(NULL);
  if (conn == NULL) {
    snprintf(open_error, sizeof open_error, "mysql_init failed");
    return NULL;
  }
#define OPT(s) (*(s) ? (s) : NULL)
  if (my_real_connect(conn, OPT(host), OPT(user), OPT(password), OPT(database), (unsigned int)port, OPT(socket),
                      0) == NULL) {
    snprintf(open_error, sizeof open_error, "%s", my_error(conn));
    my_close(conn);
    return NULL;
  }
#undef OPT
  mdb_t *db = calloc(1, sizeof *db);
  db->driver = 1;
  db->conn = conn;
  return db;
}

static int query_pg(mdb_t *db, const char *sql) {
  void *res = pq_exec(db->conn, sql);
  int st = pq_result_status(res);
  if (st != 1 && st != 2) { /* PGRES_COMMAND_OK, PGRES_TUPLES_OK */
    snprintf(db->error, sizeof db->error, "%s", pq_result_error_message(res));
    pq_clear(res);
    return -1;
  }
  db->nrows = pq_ntuples(res);
  db->nfields = pq_nfields(res);
  db->fnames = calloc(db->nfields + 1, sizeof(char *));
  db->values = calloc((size_t)db->nrows * db->nfields + 1, sizeof(char *));
  for (int c = 0; c < db->nfields; c++) db->fnames[c] = strdup(pq_fname(res, c));
  for (int r = 0; r < db->nrows; r++)
    for (int c = 0; c < db->nfields; c++)
      if (!pq_getisnull(res, r, c)) db->values[r * db->nfields + c] = strdup(pq_getvalue(res, r, c));
  pq_clear(res);
  return 0;
}

static int query_mysql(mdb_t *db, const char *sql) {
  if (my_real_query(db->conn, sql, strlen(sql)) != 0) {
    snprintf(db->error, sizeof db->error, "%s", my_error(db->conn));
    return -1;
  }
  void *res = my_store_result(db->conn);
  if (res == NULL) {
    if (my_field_count(db->conn) != 0) {
      snprintf(db->error, sizeof db->error, "%s", my_error(db->conn));
      return -1;
    }
    return 0;
  }
  db->nrows = (int)my_num_rows(res);
  db->nfields = (int)my_num_fields(res);
  db->fnames = calloc(db->nfields + 1, sizeof(char *));
  db->values = calloc((size_t)db->nrows * db->nfields + 1, sizeof(char *));
  /* The first member of MYSQL_FIELD is `char *name` in MySQL and MariaDB. */
  for (int c = 0; c < db->nfields; c++) db->fnames[c] = strdup(*(char **)my_fetch_field_direct(res, c));
  for (int r = 0; r < db->nrows; r++) {
    char **row = my_fetch_row(res);
    unsigned long *len = my_fetch_lengths(res);
    for (int c = 0; c < db->nfields; c++)
      if (row[c] != NULL) db->values[r * db->nfields + c] = dupn(row[c], len[c]);
  }
  my_free_result(res);
  return 0;
}

int mdb_query(void *h, const char *sql) {
  mdb_t *db = h;
  clear_result(db);
  db->error[0] = '\0';
  return db->driver == 0 ? query_pg(db, sql) : query_mysql(db, sql);
}

const char *mdb_error(void *h) { return ((mdb_t *)h)->error; }
int mdb_nrows(void *h) { return ((mdb_t *)h)->nrows; }
int mdb_nfields(void *h) { return ((mdb_t *)h)->nfields; }
const char *mdb_fname(void *h, int c) { return ((mdb_t *)h)->fnames[c]; }

int mdb_isnull(void *h, int r, int c) {
  mdb_t *db = h;
  return db->values[r * db->nfields + c] == NULL;
}

const char *mdb_value(void *h, int r, int c) {
  const char *v = ((mdb_t *)h)->values[r * ((mdb_t *)h)->nfields + c];
  return v ? v : "";
}

void mdb_close(void *h) {
  mdb_t *db = h;
  clear_result(db);
  if (db->driver == 0)
    pq_finish(db->conn);
  else
    my_close(db->conn);
  free(db);
}
