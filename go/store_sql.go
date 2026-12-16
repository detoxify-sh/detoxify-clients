package detoxify

import (
	"context"
	"database/sql"
	"errors"
	"strconv"
	"strings"
	"time"
)

// A SQLDialect is the kind of database a SQLStore talks to.
type SQLDialect string

// The dialects a SQLStore knows.
const (
	DialectPostgres SQLDialect = "postgres"
	// DialectMySQL is MariaDB too.
	DialectMySQL  SQLDialect = "mysql"
	DialectSQLite SQLDialect = "sqlite"
)

// DefaultCacheTable is the table a SQLStore uses unless told another.
const DefaultCacheTable = "detoxify_cache"

// SQLOptions configure a SQLStore.
type SQLOptions struct {
	// Dialect is required.
	Dialect SQLDialect
	// Table is the table's name: letters, digits and underscores, not starting with a digit.
	// The default is DefaultCacheTable.
	Table string
	// TTL is how long a result is kept, in place of the client's six hours. 0 leaves it;
	// otherwise a second or more.
	TTL time.Duration

	// now replaces the clock. For tests.
	now func() time.Time
}

// SQLStatements are the statements a SQLStore sends, for a migration or a look at what it
// does. Values are ? in order, or $1… for PostgreSQL.
type SQLStatements struct {
	CreateTable string
	Get         string
	Set         string
	Purge       string
}

var upserts = map[SQLDialect]string{
	DialectPostgres: "ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value, expires_at = EXCLUDED.expires_at",
	DialectMySQL:    "ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), expires_at = VALUES(expires_at)",
	DialectSQLite:   "ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value, expires_at = excluded.expires_at",
}

// plainName says whether a table's name is letters, digits and underscores, not starting
// with a digit.
func plainName(name string) bool {
	for i := 0; i < len(name); i++ {
		c := name[i]
		letter := c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		if !letter && (i == 0 || c < '0' || c > '9') {
			return false
		}
	}
	return name != ""
}

// NewSQLStatements returns the statements a SQLStore with this dialect and table sends. An
// empty table is DefaultCacheTable. The error says what is wrong with the dialect or the
// table's name.
func NewSQLStatements(dialect SQLDialect, table string) (SQLStatements, error) {
	upsert, known := upserts[dialect]
	if !known {
		return SQLStatements{}, errors.New(
			"detoxify: the dialect must be DialectPostgres, DialectMySQL or DialectSQLite")
	}
	if table == "" {
		table = DefaultCacheTable
	}
	// The name goes into the statement as written, so it may be nothing but a plain name.
	if !plainName(table) {
		return SQLStatements{}, errors.New(
			"detoxify: the table must be letters, digits and underscores, not starting with a digit")
	}
	numbered := func(statement string) string {
		if dialect != DialectPostgres {
			return statement
		}
		parts := strings.Split(statement, "?")
		var b strings.Builder
		for i, part := range parts {
			if i > 0 {
				b.WriteString("$" + strconv.Itoa(i))
			}
			b.WriteString(part)
		}
		return b.String()
	}
	return SQLStatements{
		CreateTable: "CREATE TABLE IF NOT EXISTS " + table +
			" (cache_key VARCHAR(80) PRIMARY KEY, cache_value TEXT NOT NULL, expires_at BIGINT NOT NULL)",
		Get: numbered("SELECT cache_value FROM " + table + " WHERE cache_key = ? AND expires_at > ?"),
		Set: numbered("INSERT INTO " + table +
			" (cache_key, cache_value, expires_at) VALUES (?, ?, ?) " + upsert),
		Purge: numbered("DELETE FROM " + table + " WHERE expires_at <= ?"),
	}, nil
}

// A SQLStore keeps results in a table of a PostgreSQL, MariaDB, MySQL or SQLite database.
// Make one with NewSQLStore.
type SQLStore struct {
	db         *sql.DB
	statements SQLStatements
	ttl        time.Duration
	now        func() time.Time
}

// NewSQLStore returns a store that keeps results in a table of your database, through a
// *sql.DB you have already opened. This package depends on no database driver; it uses
// yours.
//
//	store := detoxify.NewSQLStore(db, detoxify.SQLOptions{Dialect: detoxify.DialectPostgres})
//	err := store.CreateTable(ctx) // once, or put store.Statements().CreateTable in a migration
//	client := detoxify.New(detoxify.WithCacheStore(store))
//
// It never creates the table by itself. It panics on a nil db, a dialect it does not know, a
// table that is not a plain name or a TTL under a second, as New does on a setting that
// cannot work; NewSQLStatements checks a dialect and a name without panicking.
func NewSQLStore(db *sql.DB, options SQLOptions) *SQLStore {
	if db == nil {
		panic("detoxify: NewSQLStore needs a *sql.DB")
	}
	statements, err := NewSQLStatements(options.Dialect, options.Table)
	if err != nil {
		panic(err.Error())
	}
	checkTTL(options.TTL)
	now := options.now
	if now == nil {
		now = time.Now
	}
	return &SQLStore{db: db, statements: statements, ttl: options.TTL, now: now}
}

// Statements returns the statements the store sends.
func (s *SQLStore) Statements() SQLStatements { return s.statements }

// Get implements CacheStore. A row past its time is not read.
func (s *SQLStore) Get(ctx context.Context, key string) (string, bool, error) {
	var value string
	err := s.db.QueryRowContext(ctx, s.statements.Get, key, s.now().Unix()).Scan(&value)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	return value, err == nil, err
}

// Set implements CacheStore.
func (s *SQLStore) Set(ctx context.Context, key, value string, ttl time.Duration) error {
	if s.ttl != 0 {
		ttl = s.ttl
	}
	// The time is this machine's, in seconds since 1970, so nothing depends on the
	// database's clock or its time functions.
	expires := s.now().Unix() + int64(ttl/time.Second)
	_, err := s.db.ExecContext(ctx, s.statements.Set, key, value, expires)
	return err
}

// CreateTable creates the table if it is not there. It is never called for you.
func (s *SQLStore) CreateTable(ctx context.Context) error {
	_, err := s.db.ExecContext(ctx, s.statements.CreateTable)
	return err
}

// PurgeExpired deletes the rows past their time. They are never read, so this only saves
// space; call it from a scheduled job.
func (s *SQLStore) PurgeExpired(ctx context.Context) error {
	_, err := s.db.ExecContext(ctx, s.statements.Purge, s.now().Unix())
	return err
}
